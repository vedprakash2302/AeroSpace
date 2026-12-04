import AppKit
import Common
import SwiftUI

/// The Settings window. Opened from the menu bar or with `aerospace settings`
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()
    private static let frameAutosaveName = "AeroSpaceSettingsWindow3"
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

    func showApp(_ appId: String) {
        SettingsModel.shared.highlightedAppId = appId
        show(section: .apps)
    }

    private func makeWindow(_ model: SettingsModel) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 620),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false,
        )
        window.title = "Aeroman Settings"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 760, height: 520)
        let hostingView = NSHostingView(rootView: SettingsRootView(model: model))
        // Otherwise, the window grows to fit long lists instead of scrolling them
        hostingView.sizingOptions = [.minSize]
        window.contentView = hostingView
        window.delegate = self
        window.center()
        window.setFrameAutosaveName(Self.frameAutosaveName)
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
        if SettingsModel.shared.loginItemProblem != nil { syncStartAtLogin() }
    }

    func windowDidResignKey(_: Notification) {
        SettingsModel.shared.saveNow()
    }

    func windowWillClose(_ notification: Notification) {
        let closingWindow = (notification.object as? NSWindow) ?? window
        SettingsModel.shared.saveNow()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if closingWindow === window {
            window = nil
        }
        closingWindow?.delegate = nil
        // Detach the autosave name before releasing so a newly opened window can claim it right away
        closingWindow?.setFrameAutosaveName("")
        if let closingWindow {
            // Detach the SwiftUI hosting view after AppKit finishes closing the window so the AttributeGraph and
            // backing stores are freed even if AppKit briefly holds onto the closed NSWindow
            DispatchQueue.main.async { [weak self] in
                for sheet in closingWindow.sheets {
                    closingWindow.endSheet(sheet)
                }
                closingWindow.contentView = nil
                if self?.window == nil {
                    SettingsModel.shared.endAllKeyRecordings()
                }
            }
        }
        SettingsModel.shared.releaseViewCaches()
    }
}

struct SettingsRootView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        NavigationSplitView {
            List(SettingsSection.allCases, selection: sectionBinding) { section in
                HStack(spacing: 8) {
                    Image(systemName: section.systemImage)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(model.section == section ? Color.accentColor : .secondary)
                        .frame(width: 22, alignment: .center)
                    Text(section.title).font(.body)
                }
                .padding(.vertical, 3)
                .tag(section)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 175, ideal: 190, max: 220)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    Divider().opacity(0.6)
                    SaveStatusView(model: model)
                }
            }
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
            case .shortcuts: ShortcutsPane(model: model)
            case .workspaces: WorkspacesPane(model: model)
            case .look: LookPane(model: model)
            case .general: GeneralPane(model: model)
        }
    }
}

/// Whether the changes are saved, plus undo/redo
private struct SaveStatusView: View {
    @ObservedObject var model: SettingsModel
    @State private var showProblems = false

    var body: some View {
        HStack(spacing: 8) {
            Button {
                showProblems.toggle()
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(color)
                        .frame(width: 7, height: 7)
                    Text(text)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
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

    private var color: Color {
        switch model.saveState {
            case .saved: model.warnings.isEmpty ? .green : .orange
            case .pending: .secondary
            case .invalid, .failed: .red
        }
    }

    private var text: String {
        switch model.saveState {
            case .saved: model.warnings.isEmpty ? "Saved" : "Saved · \(model.warnings.count)"
            case .pending: "Saving…"
            case .invalid: "\(model.allErrors.count) problem\(model.allErrors.count == 1 ? "" : "s")"
            case .failed: "Couldn't save"
        }
    }

    private var helpText: String {
        switch model.saveState {
            case .saved: model.warnings.isEmpty
            ? "Changes are saved and applied automatically"
            : "Saved with \(model.warnings.count) config note\(model.warnings.count == 1 ? "" : "s"). Click for details"
            case .pending: "Saving changes…"
            case .invalid: "Config has errors so latest changes aren't saved yet. Click for details"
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
                        .help("Keeps how Aeroman behaves. Workspaces that your shortcuts switch to stay around when empty")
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

/// Anchored top header bar shared across all Settings panes
struct PaneHeaderBar<Trailing: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let trailing: () -> Trailing

    init(title: String, subtitle: String, @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                trailing()
            }
            .padding(.horizontal, 22)
            .padding(.top, 20)
            .padding(.bottom, 14)
            Divider().opacity(0.6)
        }
    }
}

/// A pane with a fixed calm header bar and a grouped macOS Form beneath it
struct SettingsPane<Trailing: View, Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let content: () -> Content

    init(
        title: String,
        subtitle: String,
        @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() },
        @ViewBuilder content: @escaping () -> Content,
    ) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
        self.content = content
    }

    var body: some View {
        VStack(spacing: 0) {
            PaneHeaderBar(title: title, subtitle: subtitle, trailing: trailing)
            Form {
                content()
            }
            .formStyle(.grouped)
        }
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
                .font(.system(.callout, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .frame(minWidth: isWide ? nil : 20)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .foregroundStyle(isSelected ? Color.white : .primary)
                .background(Capsule().fill(isSelected ? Color.accentColor : Color.primary.opacity(0.08)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.22, dampingFraction: 0.85), value: isSelected)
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

    /// Friendly human description of what a key binding currently does (used in shortcut conflict popovers)
    func describeBinding(_ binding: KeyBindingDraft) -> String {
        if let query = focusAppQuery(of: binding.commands) {
            let resolved = doc.resolveApp(query: query, knownApps: knownApps)
            return "Jump to \(resolved.name)"
        }
        if let meaning = shortcutMeaning(binding.commands) {
            if meaning.family.hasPrefix("scratchpad ") {
                let padName = String(meaning.family.dropFirst("scratchpad ".count))
                let appId = doc.scratchpads.first { $0.name == padName }?.scratchpad.appId ?? padName
                return "Pop-up \(app(appId).name)"
            }
            return meaning.title
        }
        return binding.commands.joined(separator: ", ")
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
    ("Jump to an app", "focus-app "),
    ("Float the window", "layout floating"),
    ("Tile the window", "layout tiling"),
    ("Pin the window to all workspaces", "sticky on"),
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
