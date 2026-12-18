import AppKit
import Common
import SwiftUI

/// A panel over the focused window with quick actions: tile, float or pin it, fill the screen, and send it to a workspace.
/// It can remember the change for every window of the app as a rule in the config. See: `aerospace window-panel`
@MainActor
final class WindowPanel: NSObject, NSWindowDelegate {
    static let shared = WindowPanel()
    private var panel: KeyablePanel? = nil
    private var keyMonitor: Any? = nil
    private let state = WindowPanelState()
    /// Tells a fade-out that the panel was shown again meanwhile
    private var showCount = 0

    override private init() {}

    var isShown: Bool { panel?.isVisible == true }

    func toggle(for window: Window) async {
        if let panel, panel.isVisible, state.windowId == window.windowId {
            close()
            return
        }
        // The panel reads the app's settings, also before Settings has ever opened
        SettingsModel.shared.reloadIfFileChanged()
        showCount += 1
        await state.load(window)
        let panel = panel ?? makePanel()
        self.panel = panel
        if panel.contentView == nil { panel.contentView = makeContentView() }
        await place(panel, animated: false)
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.15
            panel.animator().alphaValue = 1
        }, completionHandler: nil)
        installKeyMonitor()
    }

    func close() {
        guard let panel, panel.isVisible else { return }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        let showCount = showCount
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            panel.animator().alphaValue = 0
        } completionHandler: {
            MainActor.assumeIsolated {
                guard self.showCount == showCount else { return } // Shown again
                panel.orderOut(nil)
                // Its views go away, e.g. a shortcut recorder, which resumes the hotkeys that it paused
                panel.contentView = nil
            }
        }
    }

    private func makePanel() -> KeyablePanel {
        let panel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 240),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false,
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        panel.contentView = makeContentView()
        return panel
    }

    private func makeContentView() -> NSView {
        let hostingView = NSHostingView(rootView: WindowPanelView(state: state, panel: self))
        hostingView.sizingOptions = [.intrinsicContentSize]
        return hostingView
    }

    /// Centered on the window, inside its screen
    private func place(_ panel: NSPanel, animated: Bool) async {
        panel.contentView?.layoutSubtreeIfNeeded()
        let size = panel.contentView?.fittingSize ?? panel.frame.size
        guard let window = Window.get(byId: state.windowId) else { return }
        let rect = try? await window.getAxRect(.nonCancellable)
        let mainHeight = mainMonitorInfo.height
        let center = rect.map { CGPoint(x: $0.topLeftX + $0.width / 2, y: mainHeight - ($0.topLeftY + $0.height / 2)) }
            ?? CGPoint(x: NSScreen.main?.frame.midX ?? 600, y: NSScreen.main?.frame.midY ?? 400)
        var frame = NSRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main {
            let visible = screen.visibleFrame.insetBy(dx: 12, dy: 12)
            frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        }
        panel.setFrame(frame, display: true, animate: animated)
        panel.invalidateShadow()
    }

    private func installKeyMonitor() {
        if keyMonitor != nil { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let keyCode = event.keyCode
            let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
            let isHandled = MainActor.assumeIsolated { WindowPanel.shared.handleKey(keyCode: keyCode, key: key, hasModifiers: !flags.isEmpty) }
            return isHandled ? nil : event
        }
    }

    private func handleKey(keyCode: UInt16, key: String, hasModifiers: Bool) -> Bool {
        guard let panel, panel.isKeyWindow, !SettingsModel.shared.isRecordingKey else { return false }
        if keyCode == 53 || keyCode == 36 { // Esc, Return
            close()
            return true
        }
        if hasModifiers { return false }
        switch key {
            case "t": perform(.placement(.tile))
            case "f": perform(.placement(.float))
            case "p": perform(.placement(.pin))
            case "u": perform(.placement(.popup))
            case "k" where state.isPopupApp: perform(.togglePopupPin)
            case "g" where state.isPopupApp: perform(.togglePopupTile)
            case "m": perform(.fullscreen)
            case "s": perform(.toggleKeepLive)
            case "r" where !state.isPopupApp: state.setRemembers(!state.remembers)
            default:
                guard state.workspaceNames.contains(key) else { return false }
                perform(.send(key))
        }
        return true
    }

    func perform(_ action: WindowPanelState.Action) {
        Task.startUnstructured {
            await self.state.perform(action)
            if case .send = action {
                self.close()
            } else if let panel = self.panel {
                try await Task.sleep(for: .milliseconds(120)) // The window moves after the layout changes
                await self.place(panel, animated: true)
            }
        }
    }

    func windowDidResignKey(_: Notification) {
        // A popover of the panel, e.g. about a shortcut that's taken, gets the keyboard right after
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let panel = self.panel, !panel.isKeyWindow else { return }
                if let key = NSApp.keyWindow, key.parent === panel { return }
                self.close()
            }
        }
    }
}

final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class WindowPanelState: ObservableObject {
    enum Action {
        /// Tile, float or pin this window. Pop-up is a setting of the app, so it's saved for every window of the app
        case placement(Placement)
        /// Temporarily pin a pop-up open across apps and workspaces without modifying config
        case togglePopupPin
        /// Temporarily tile a pop-up on the current workspace without modifying config
        case togglePopupTile
        /// Keep this window live and unhidden across apps and workspaces (e.g. while screen sharing) without changing layout
        case toggleKeepLive
        case fullscreen
        case send(String)
    }

    @Published private(set) var windowId = OpaqueWindowId(0)
    @Published private(set) var app = AppIdentity(appId: "", name: "")
    @Published private(set) var title = ""
    @Published private(set) var workspace = ""
    @Published private(set) var isFloating = false
    @Published private(set) var isTiled = false
    @Published private(set) var isSticky = false
    @Published private(set) var isFullscreen = false
    @Published private(set) var isKeptLive = false
    @Published private(set) var isAutoDetectedShared = false
    @Published private(set) var isPopupApp = false
    @Published private(set) var appHasKeptOpenPopup = false
    /// The app's pop-up in the config. See: isPopupApp
    var popupName: String? { SettingsModel.shared.doc.scratchpadName(appId: app.appId) }
    /// When the panel opened, so that remembering doesn't change what the checkbox says
    @Published private(set) var appTiles = true
    /// Dialogs open floating, whatever the app's settings for other windows say
    @Published private(set) var isDialog = false
    /// It opened while the app already had a window. See: handleExtraWindow
    @Published private(set) var extraWindow: ExtraWindowKind? = nil
    /// Changes are also saved as a rule for every window of the app
    @Published private(set) var remembers = false
    @Published private(set) var workspaceNames: [String] = []
    @Published private(set) var problem: String? = nil

    func load(_ window: Window) async {
        let title = (try? await window.getTitle(.nonCancellable)) ?? ""
        windowId = window.windowId
        let appId = window.app.rawAppBundleId ?? ""
        app = AppIdentity(appId: appId, name: window.app.name ?? appId)
        self.title = title
        remembers = false
        problem = nil
        workspaceNames = SettingsModel.shared.workspaceNames
        isPopupApp = !appId.isEmpty && SettingsModel.shared.doc.scratchpadName(appId: appId) != nil
        appTiles = SettingsModel.shared.doc.behavior(of: app).layout == .tile
        isDialog = await isDialogWindow(window)
        refreshAutoDetectedSharedWindows(force: true)
        refresh()
    }

    private func refresh() {
        guard let window = Window.get(byId: windowId) else { return }
        workspace = window.nodeWorkspace?.name ?? ""
        isFloating = window.isFloating
        isTiled = window.parent is TilingContainer || window.isTiledPopup
        isSticky = window.isSticky
        isFullscreen = window.isFullscreen || isFilledFloatingWindow(window)
        isKeptLive = window.isKeptLive
        isAutoDetectedShared = window.isAutoDetectedShared && !window.isManuallyKeptLive
        extraWindow = window.extraWindow
        appHasKeptOpenPopup = isPopupApp && window.app.hasPinnedOrTiledPopupOnAnyWorkspace
    }

    /// Docked as a call, or another window of the app whose title says it's a call. The main window never is
    var isCallWindow: Bool {
        extraWindow == .call || extraWindow != nil && isCallTitle(title)
    }

    var placement: Placement {
        isPopupApp ? .popup : isSticky ? .pin : isFloating ? .float : .tile
    }

    var isTemporarilyPinnedPopup: Bool { isPopupApp && isSticky }
    var isTemporarilyTiledPopup: Bool { isPopupApp && isTiled }

    var canRemember: Bool { rememberProblem(placement) == nil }

    /// For another window of the app, only a choice that its settings can give the next window. See: remember
    func rememberProblem(_ placement: Placement) -> String? {
        guard extraWindow != nil else { return nil }
        let doc = SettingsModel.shared.doc
        let titlePlacement = doc.titleRulesPlacement(app, title: title)
        let byTitle = "A rule for windows with this title decides"
        switch placement {
            case .pin:
                return isCallWindow ? nil : "Other \(app.name) windows can't be pinned without its main window"
            case .float:
                if titlePlacement == .tile { return byTitle }
                return doc.rulesPin(app, title: title) ? "The rules for \(app.name) pin windows like this one" : nil
            case .tile:
                if titlePlacement == .tile { return nil }
                if titlePlacement != nil { return byTitle }
                // Remembering adds `layout tiling` to the app's rule only if the app doesn't tile yet
                let tilesByRule = !appTiles || doc.rulesPlacement(app, title: title) == .tile
                return isDialog && !tilesByRule ? "Dialogs open floating unless a rule tiles them" : nil
            case .popup: return nil
        }
    }

    /// Other windows of the app tile only along with its main window. See: remember
    var remembersTileForEveryWindow: Bool {
        extraWindow != nil && placement == .tile && !appTiles
    }

    func perform(_ action: Action) async {
        if case .placement(let placement) = action, placement == .popup || isPopupApp {
            if placement == .popup && isPopupApp && (isTemporarilyPinnedPopup || isTemporarilyTiledPopup || appHasKeptOpenPopup) {
                let windowId = windowId
                if let token = RunSessionGuard.isServerEnabled, let pid = Window.get(byId: windowId)?.app.pid {
                    try? await runLightSession(.menuBarButton, token) {
                        returnKeptOpenPopupToPopupMode(pid: pid)
                    }
                }
                if windowId != self.windowId { return }
                self.problem = nil
                refresh()
                return
            }
            return await changePopup(to: placement)
        }
        // The panel can be opened for another window meanwhile
        let windowId = windowId
        let app = app
        let remembers = remembers
        let isCallWindow = isCallWindow
        let isExtraWindow = extraWindow != nil
        let canRememberAction = if case .placement(let placement) = action { rememberProblem(placement) == nil } else { true }
        let command: String = switch action {
            case .placement(let placement): command(for: placement)
            case .togglePopupPin: "sticky"
            case .togglePopupTile: "layout floating tiling"
            case .toggleKeepLive: "keep-live"
            case .fullscreen: "fullscreen"
            case .send(let workspace): "move-node-to-workspace \(workspace)"
        }
        if command.isEmpty { return }
        let problem = await SettingsModel.shared.run(command, windowId: windowId)
        if remembers && canRememberAction { remember(action, app: app, isCallWindow: isCallWindow, isExtraWindow: isExtraWindow) }
        if windowId != self.windowId { return }
        self.problem = problem
        refresh()
        if !canRemember { self.remembers = false }
    }

    private func command(for placement: Placement) -> String {
        switch placement {
            case .tile: "layout tiling"
            case .float: isSticky ? "sticky off" : "layout floating"
            case .pin: "sticky on"
            case .popup: "" // See: changePopup
        }
    }

    /// Makes the app a pop-up, or stops it being one. It's a setting of the app, so it's saved right away for every window
    /// of the app. The window is changed too, before the saved config is reloaded
    private func changePopup(to placement: Placement) async {
        let model = SettingsModel.shared
        let app = app
        let windowId = windowId
        guard !app.appId.isEmpty, placement != self.placement else { return }
        model.edit { doc in doc.setPlacement(placement, of: app, knownApps: model.knownApps) }
        model.saveNow()
        if placement == .popup {
            guard let name = popupName, let pad = model.doc.scratchpads.first(where: { $0.name == name })?.scratchpad else { return }
            config.scratchpads[name] = pad
            if let window = Window.get(byId: windowId) {
                let allAppWindows = Workspace.all.flatMap(\.allLeafWindowsRecursive)
                    + macosMinimizedWindowsContainer.children.filterIsInstance(of: Window.self)
                floatNewlyConfiguredScratchpadTiles(
                    allAppWindows.filter { $0.app.pid == window.app.pid },
                    previousScratchpadAppIds: [],
                )
                summonScratchpadWindow(window, pad, to: globalFocus.workspace, frame: .configured)
            }
            problem = nil
        } else {
            if let window = Window.get(byId: windowId) {
                clearTiledPopupHiddenForInvisibleWorkspace(pid: window.app.pid)
                if placement != .pin {
                    clearStickyOnAllPopupWindows(pid: window.app.pid)
                }
            }
            for (name, pad) in config.scratchpads where pad.appId == app.appId {
                config.scratchpads[name] = nil
                forgetChosenScratchpadSize(name)
            }
            forgetStalePopupWindows()
            let problem = await model.run(command(for: placement), windowId: windowId)
            if windowId != self.windowId { return } // The panel was opened for another window meanwhile
            self.problem = problem
        }
        isPopupApp = placement == .popup
        remembers = false
        refresh()
    }

    func setRemembers(_ isOn: Bool) {
        remembers = isOn && canRemember
        guard remembers else { return }
        remember(.placement(placement), app: app, isCallWindow: isCallWindow, isExtraWindow: extraWindow != nil)
    }

    /// For another window of the app, the placement is remembered for the app's other windows. See: handleExtraWindow
    private func remember(_ action: Action, app: AppIdentity, isCallWindow: Bool, isExtraWindow: Bool) {
        let model = SettingsModel.shared
        if app.appId.isEmpty { return }
        model.edit { doc in
            let knownApps = model.knownApps
            switch action {
                // A pop-up window floats and is never pinned, which isn't a reason to stop it being a pop-up
                case .placement where doc.scratchpadName(appId: app.appId) != nil: break
                case .placement(.popup): break
                // Only about calls: a call floats because it's pinned, which says nothing about other windows of the app
                case .placement(.pin) where isCallWindow: doc.setCallsFollow(true, of: app)
                case .placement(.pin) where isExtraWindow: break // See: canRemember
                case .placement(let placement) where isExtraWindow:
                    if isCallWindow { doc.setCallsFollow(false, of: app) }
                    doc.setOtherWindowsTile(placement == .tile, of: app)
                    // Like the main window, so that one tiles too
                    if placement == .tile && doc.behavior(of: app).layout != .tile { doc.setPlacement(.tile, of: app, knownApps: knownApps) }
                case .placement(let placement): doc.setPlacement(placement, of: app, knownApps: knownApps)
                case .send(let workspace): doc.setWorkspace(workspace, of: app, knownApps: knownApps)
                case .togglePopupPin, .togglePopupTile, .toggleKeepLive, .fullscreen: break
            }
        }
    }
}

private struct WindowPanelView: View {
    @ObservedObject var state: WindowPanelState
    let panel: WindowPanel

    var body: some View {
        let content = VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(nsImage: SettingsModel.shared.icon(state.app.appId))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(state.title.isEmpty ? state.app.name : state.title)
                            .font(.headline)
                            .lineLimit(1)
                        if state.isPopupApp {
                            Text("Pop-up")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.teal)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(Color.teal.opacity(0.15)))
                        }
                        if state.isTemporarilyPinnedPopup {
                            Text("Pinned open")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(Color.orange.opacity(0.15)))
                        } else if state.isTemporarilyTiledPopup {
                            Text("Tiled")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.blue)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(Color.blue.opacity(0.15)))
                        }
                        if state.isKeptLive {
                            Text(state.isAutoDetectedShared ? "Sharing" : "Live")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.red)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(Color.red.opacity(0.15)))
                        }
                    }
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if !state.app.appId.isEmpty {
                    Button {
                        let appId = state.app.appId
                        panel.close()
                        SettingsWindowController.shared.showApp(appId)
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Color.primary.opacity(0.06)))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help("Configure \(state.app.name) in Settings")
                }
            }

            HStack(spacing: 8) {
                ForEach(Placement.allCases) { placement in
                    PlacementButton(placement: placement, isOn: state.placement == placement) {
                        panel.perform(.placement(placement))
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            if state.isPopupApp {
                HStack(spacing: 8) {
                    ModifierToggleButton(
                        title: "Keep open",
                        systemImage: state.isTemporarilyPinnedPopup ? "pin.fill" : "pin",
                        key: "K",
                        isOn: state.isTemporarilyPinnedPopup,
                    ) {
                        panel.perform(.togglePopupPin)
                    }
                    .help("Temporarily keep this pop-up open across apps and workspaces. Doesn't change your config")

                    ModifierToggleButton(
                        title: "Tile for now",
                        systemImage: "rectangle.split.2x1",
                        key: "G",
                        isOn: state.isTemporarilyTiledPopup,
                    ) {
                        panel.perform(.togglePopupTile)
                    }
                    .help("Temporarily tile this pop-up on the current workspace. Doesn't change your config")
                }
            }

            HStack(spacing: 8) {
                ModifierToggleButton(
                    title: "Fill screen",
                    systemImage: "arrow.up.left.and.arrow.down.right",
                    key: "M",
                    isOn: state.isFullscreen,
                ) {
                    panel.perform(.fullscreen)
                }
                .help("Only this window. It isn't remembered for the app")

                ModifierToggleButton(
                    title: state.isAutoDetectedShared ? "Live (Sharing)" : "Keep live",
                    systemImage: state.isKeptLive ? "record.circle.fill" : "record.circle",
                    key: "S",
                    isOn: state.isKeptLive,
                ) {
                    panel.perform(.toggleKeepLive)
                }
                .help("Keep this window live and unhidden across apps and workspaces while sharing. Doesn't change its layout or your config")
            }

            if !state.workspaceNames.isEmpty {
                HStack(spacing: 6) {
                    Text("Send to").foregroundStyle(.secondary)
                    ForEach(state.workspaceNames.prefix(9), id: \.self) { name in
                        Chip(title: name, isSelected: name == state.workspace) { panel.perform(.send(name)) }
                            .focusable(false)
                    }
                }
                .font(.callout)
            }

            Divider().opacity(0.5)

            if state.isPopupApp, let name = state.popupName {
                PopupSizeControls(
                    model: SettingsModel.shared,
                    name: name,
                    windowId: state.windowId,
                    isTiled: state.isTemporarilyTiledPopup,
                )
            }

            AppShortcutRow(model: SettingsModel.shared, app: state.app, isPopup: state.isPopupApp)

            if !state.isPopupApp {
                rememberRow
            }

            if let problem = state.problem {
                Text(problem).font(.caption).foregroundStyle(.red).lineLimit(2)
            }
        }
        .padding(18)
        .frame(width: 500)
        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: state.placement)
        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: state.isSticky)
        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: state.isFloating)
        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: state.isFullscreen)
        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: state.isKeptLive)
        .animation(.easeOut(duration: 0.14), value: state.remembers)

        content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var rememberRow: some View {
        HStack {
            Toggle(isOn: Binding(get: { state.remembers }, set: { state.setRemembers($0) })) {
                Text(rememberTitle).lineLimit(1)
            }
            .toggleStyle(.checkbox)
            .focusable(false)
            .disabled(!state.canRemember)
            .help(state.rememberProblem(state.placement) ?? "")
            Spacer(minLength: 4)
            if state.remembers {
                Text("Saved")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            } else {
                Text("R")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var subtitle: String {
        let showsAppName = !state.title.isEmpty && state.title != state.app.name
        let workspace = state.workspace.isEmpty ? nil : "Workspace \(state.workspace)"
        return [showsAppName ? state.app.name : nil, workspace].compactMap { $0 }.joined(separator: " · ")
    }

    private var rememberTitle: String {
        if state.placement == .pin && state.isCallWindow { return "Always pin \(state.app.name) calls" }
        if state.remembersTileForEveryWindow { return "Always tile every \(state.app.name) window" }
        return state.extraWindow != nil ? "Always do this for other \(state.app.name) windows" : "Always do this for \(state.app.name)"
    }
}

/// The size of the app's pop-up. The pop-up on the screen follows (without cancelling pin or tile keep-open state)
private struct PopupSizeControls: View {
    @ObservedObject var model: SettingsModel
    let name: String
    let windowId: OpaqueWindowId
    let isTiled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Pop-up size").font(.callout.weight(.semibold))
                if isTiled {
                    Spacer()
                    Text("Applies when floating")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            PopupSizeSlider(title: "Width", value: binding(\.widthPercent))
            PopupSizeSlider(title: "Height", value: binding(\.heightPercent))
        }
    }

    /// The size in effect, which can be one that the pop-up was resized to and isn't saved yet. See: rememberScratchpadSize
    private var pad: Scratchpad? {
        scratchpadWithChosenSize(name) ?? model.doc.scratchpads.first { $0.name == name }?.scratchpad
    }

    private func binding(_ keyPath: WritableKeyPath<Scratchpad, Int>) -> Binding<Double> {
        Binding(
            get: { Double(pad?[keyPath: keyPath] ?? 70) },
            set: { value in
                guard let current = pad else { return }
                var pad = current
                pad[keyPath: keyPath] = Int(value.rounded())
                if pad == current { return }
                forgetChosenScratchpadSize(name)
                model.edit { $0.setScratchpad(name, pad) }
                config.scratchpads[name] = pad // Until the saved config is reloaded
                if let window = Window.get(byId: windowId), let workspace = window.nodeWorkspace {
                    resizeScratchpadWindowInPlace(window, to: pad, in: workspace)
                }
            },
        )
    }
}

/// Whole percents, like the config. Any of them, as a pop-up keeps the size it's resized to
private struct PopupSizeSlider: View {
    let title: String
    @Binding var value: Double

    var body: some View {
        HStack(spacing: 10) {
            Text(title).frame(width: 50, alignment: .leading)
            Slider(value: $value, in: 10 ... 100) // What the config allows
            Text("\(Int(value.rounded()))%")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 40, alignment: .trailing)
        }
    }
}

/// The app's shortcut: it shows and hides a pop-up, and switches to any other app
private struct AppShortcutRow: View {
    @ObservedObject var model: SettingsModel
    let app: AppIdentity
    let isPopup: Bool

    var body: some View {
        let shortcut = model.doc.appShortcutKey(for: app) ?? ""
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text("Shortcut").font(.callout.weight(.semibold))
                Text(isPopup ? "Shows and hides \(app.name)" : "Switches to \(app.name)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            KeyRecorder(
                model: model,
                notation: shortcut,
                onClear: { model.edit { _ = $0.setAppShortcutKey(nil, for: app) } },
                conflictDescription: { candidate in
                    model.doc.bindingConflict(for: candidate, ignoringKey: shortcut.isEmpty ? nil : shortcut).map(model.describeBinding)
                },
            ) { recorded in
                model.edit { _ = $0.setAppShortcutKey(recorded, for: app, replaceConflict: true) }
            }
        }
        .disabled(app.appId.isEmpty)
    }
}

/// One of Tile, Float, Pin and Pop-up. Exactly one is on
private struct PlacementButton: View {
    let placement: Placement
    let isOn: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: placement.systemImage)
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: 18, height: 18)
                    Text(placement.title).font(.callout.weight(.semibold)).lineLimit(1).fixedSize()
                    Spacer(minLength: 0)
                    Text(placement.key)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(isOn ? Color.white.opacity(0.75) : .secondary)
                }
                Text(placement.explanation)
                    .font(.caption2)
                    .foregroundStyle(isOn ? Color.white.opacity(0.8) : .secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(isOn ? Color.white : .primary)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isOn ? Color.accentColor : Color.primary.opacity(isHovered ? 0.11 : 0.065)),
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { isHovered = $0 }
        .help(placement.help)
    }
}

extension Placement {
    /// In the window panel
    fileprivate var key: String {
        switch self {
            case .tile: "T"
            case .float: "F"
            case .pin: "P"
            case .popup: "U"
        }
    }
}

private struct ModifierToggleButton: View {
    let title: String
    let systemImage: String
    let key: String
    let isOn: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 2)
                Text(key)
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .opacity(0.65)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .frame(maxWidth: .infinity)
            .foregroundStyle(isOn ? Color.accentColor : .primary)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isOn ? Color.accentColor.opacity(0.14) : Color.primary.opacity(isHovered ? 0.09 : 0.05)),
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(isOn ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08), lineWidth: 0.75),
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { isHovered = $0 }
    }
}

@MainActor
private func isDialogWindow(_ window: Window) async -> Bool {
    guard let window = window as? MacWindow else { return false }
    let level = try? await window.macApp.getWindowLevel(window.windowId, .nonCancellable)
    return (try? await window.macApp.getAxUiElementWindowType(window.windowId, level, .nonCancellable)) == .dialog
}
