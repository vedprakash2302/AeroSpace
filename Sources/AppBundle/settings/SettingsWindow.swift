import AppKit
import Common
import SwiftUI

/// A recalled window stays where the user put it if possible. When displays change, keep
/// the title bar and controls reachable without moving any of the user's other windows.
func settingsRecallFrame(_ frame: CGRect, on visible: CGRect, minimum: CGSize) -> CGRect {
    if visible.contains(frame) { return frame }
    let width = max(minimum.width, min(frame.width, visible.width))
    let height = max(minimum.height, min(frame.height, visible.height))
    let sameDisplay = visible.contains(CGPoint(x: frame.midX, y: frame.midY))
    let x = sameDisplay ? frame.minX : (visible.midX - width / 2).rounded()
    let y = sameDisplay ? frame.maxY - height : (visible.midY - height / 2).rounded()
    return CGRect(
        x: max(visible.minX, min(x, visible.maxX - width)),
        y: min(visible.maxY - height, max(y, visible.minY)),
        width: width, height: height,
    )
}

/// The single, unmanaged Settings window. Keep on Top lasts until it closes.
/// Aeroman stays `.accessory` even while Settings is open: on macOS 14+, cooperative activation silently
/// ignores `NSRunningApplication.activate()` from a background `.regular` app, which would break all
/// pop-up and focus shortcuts whenever Settings is left open behind another window.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate, ObservableObject {
    static let shared = SettingsWindowController()
    private static let frameAutosaveName = "AeroSpaceSettingsWindow3"
    private var window: NSWindow?
    private var keyMonitor: Any?
    private var previousApp: NSRunningApplication?
    @Published private(set) var keepsOnTop = false

    override private init() {}

    func show(section: SettingsSection? = nil, on screen: NSScreen? = nil) {
        rememberApp(NSWorkspace.shared.frontmostApplication)
        let target = screen ?? focusedScreen()
        let model = SettingsModel.shared
        model.reloadIfFileChanged()
        if let section { model.section = section }
        if window == nil {
            window = makeWindow(model)
            installKeyMonitor()
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(appActivated), name: NSWorkspace.didActivateApplicationNotification, object: nil,
            )
        }
        guard let window else { return }
        if NSApp.activationPolicy() != .accessory { NSApp.setActivationPolicy(.accessory) }
        if NSApp.isHidden { NSApp.unhide(nil) }
        if window.isMiniaturized { window.deminiaturize(nil) }
        if let target, !window.styleMask.contains(.fullScreen) {
            let frame = settingsRecallFrame(window.frame, on: target.visibleFrame, minimum: window.minSize)
            if frame != window.frame { window.setFrame(frame, display: true) }
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.attachedSheet?.makeKeyAndOrderFront(nil)
    }

    var isFocused: Bool {
        guard let window, NSApp.isActive, window.isVisible, !window.isMiniaturized else { return false }
        return window.isKeyWindow || window.attachedSheet?.isKeyWindow == true || NSApp.keyWindow?.parent === window
    }

    /// A second press hands focus back without closing Settings or switching workspaces.
    func returnToPreviousApp() {
        if let previousApp, !previousApp.isTerminated {
            MacApp.activateNow(previousApp)
        } else {
            globalFocus.windowOrNil?.nativeFocus()
        }
    }

    // Also track apps visited via clicks or Cmd-Tab between two uses of the shortcut.
    @objc private func appActivated(_ notification: Notification) {
        rememberApp(notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
    }

    private func rememberApp(_ app: NSRunningApplication?) {
        guard let app, app.processIdentifier != myPid, app.activationPolicy == .regular,
              app.bundleIdentifier != lockScreenAppBundleId else { return }
        previousApp = app
    }

    private func focusedScreen() -> NSScreen? {
        let screens = NSScreen.screens
        let id = globalFocus.workspace.workspaceMonitorInfo.displayId
        return screens.first { $0.stableDisplayId == id } ?? screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? screens.first
    }

    func toggleKeepOnTop() {
        guard let window else { return }
        keepsOnTop.toggle()
        window.level = keepsOnTop ? .floating : .normal
        window.collectionBehavior = keepsOnTop ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.moveToActiveSpace]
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
        window.collectionBehavior = [.moveToActiveSpace]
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
                guard !SettingsModel.shared.isRecordingKey,
                      let window = SettingsWindowController.shared.window, window.isKeyWindow, window.attachedSheet == nil,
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
            NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.didActivateApplicationNotification, object: nil)
            previousApp = nil
            keepsOnTop = false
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
        HStack(spacing: 0) {
            VStack(spacing: 3) {
                ForEach(SettingsSection.allCases) { section in
                    if section == .layout || section == .general {
                        Divider().padding(.horizontal, 8).padding(.vertical, 8)
                    }
                    let selected = model.section == section
                    Button { model.section = section } label: {
                        HStack(spacing: 9) {
                            Image(systemName: section.systemImage)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(selected ? Color.accentColor : .secondary)
                                .frame(width: 20)
                            Text(section.title).fontWeight(selected ? .semibold : .regular)
                        }
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                        .background(.primary.opacity(selected ? 0.09 : 0), in: .rect(cornerRadius: 8))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
                Spacer()
                Divider()
                SaveStatusView(model: model)
            }
            .padding(.top, 51)
            .padding(.horizontal, 10)
            .frame(width: 174)
            .background(.regularMaterial)
            Divider()
            VStack(spacing: 0) {
                if let problem = model.loadProblem {
                    Banner(text: problem, systemImage: "exclamationmark.octagon.fill", color: .red) {
                        Button("Edit configuration…") { model.isShowingConfigEditor = true }
                    }
                }
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .id(model.section)
            }
            .padding(.horizontal, 24)
            .background(Color(nsColor: .controlBackgroundColor))
        }
        .ignoresSafeArea(.container, edges: .top)
        .sheet(isPresented: $model.isShowingConfigEditor) { ConfigEditorSheet(model: model) }
    }

    @ViewBuilder private var detail: some View {
        switch model.section {
            case .apps where model.isLoadingApps: ProgressView("Loading apps…")
            case .apps: AppsPane(model: model)
            case .shortcuts: ShortcutsPane(model: model)
            case .automations: AutomationsPane(model: model)
            case .layout: LayoutPane(model: model)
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
        .padding(.horizontal, 5)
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
                Button("Edit configuration…") { model.isShowingConfigEditor = true }
                if model.doc.isConfigVersionOutdated {
                    Button("Update format") { model.doc.updateConfigVersion() }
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

private struct KeepSettingsOnTopButton: View {
    @ObservedObject private var controller = SettingsWindowController.shared

    var body: some View {
        let pinned = controller.keepsOnTop
        Button(action: controller.toggleKeepOnTop) {
            Image(systemName: pinned ? "pin.fill" : "pin")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(pinned ? Color.accentColor : .secondary)
                .frame(width: 28, height: 26)
                .background(.tint.opacity(pinned ? 0.12 : 0), in: .rect(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Keep Settings on Top")
        .accessibilityValue(pinned ? "On" : "Off")
        .help(pinned ? "Stop keeping Settings on top" : "Keep Settings on top until you close it")
    }
}

/// The pane title and its primary action stay put while the content scrolls.
struct PaneHeaderBar<Trailing: View>: View {
    let title: String
    @ViewBuilder let trailing: () -> Trailing

    init(_ title: String, @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }) {
        self.title = title
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(title).font(.system(size: 20, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            trailing()
            KeepSettingsOnTopButton()
        }
        .frame(height: 60)
    }
}

struct PaneTabs<T: CaseIterable & Hashable & RawRepresentable>: View where T.RawValue == String {
    @Binding var selection: T

    var body: some View {
        HStack(spacing: 23) {
            ForEach(Array(T.allCases), id: \.self) { tab in
                let active = selection == tab
                Button { selection = tab } label: {
                    Text(tab.rawValue)
                        .fontWeight(active ? .semibold : .medium)
                        .foregroundStyle(active ? Color.primary : .secondary)
                        .frame(height: 35)
                        .overlay(alignment: .bottom) {
                            if active { Capsule().fill(.tint).frame(height: 2) }
                        }
                        .contentShape(Rectangle())
                }
                .accessibilityAddTraits(active ? .isSelected : [])
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .background(alignment: .bottom) { Divider() }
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
        shortcutName(binding.commands) ?? binding.commands.map(actionName).joined(separator: " → ")
    }

    func actionName(_ command: String) -> String {
        commonCommands.first { $0.command == command }?.title ?? shortcutName([command]) ?? command
    }

    private func shortcutName(_ commands: [String]) -> String? {
        if let query = focusAppQuery(of: commands) {
            let resolved = doc.resolveApp(query: query, knownApps: knownApps)
            return "Jump to \(resolved.name)"
        }
        if let meaning = shortcutMeaning(commands) {
            if meaning.family.hasPrefix("scratchpad ") {
                let padName = String(meaning.family.dropFirst("scratchpad ".count))
                let appId = doc.scratchpads.first { $0.name == padName }?.scratchpad.appId ?? padName
                return "Pop-up \(app(appId).name)"
            }
            return meaning.title
        }
        return nil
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
    ("Move pointer to the focused display", ConfigDocument.pointerToDisplay),
    ("Move pointer to the focused window", "move-mouse window-lazy-center"),
    ("Center the focused window", "center"),
    ("Float or tile the window", "layout floating tiling"),
    ("Pin or unpin the window", "sticky"),
    ("Keep the window live", "keep-live"),
    ("Float the window", "layout floating"),
    ("Tile the window", "layout tiling"),
    ("Pin the window", "sticky on"),
    ("Unpin the window", "sticky off"),
    ("Send the window to workspace 1", "move-node-to-workspace 1"),
    ("Go to workspace 1", "workspace 1"),
    ("Fill the screen", "fullscreen"),
    ("Show the window panel", "window-panel"),
    ("Open Aeroman Settings", "settings"),
    ("Back to normal shortcuts", "mode main"),
    ("Reload configuration", "reload-config"),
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
            ActionChooser(model: .shared, title: "Add action") { commands.append($0) }
        }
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
