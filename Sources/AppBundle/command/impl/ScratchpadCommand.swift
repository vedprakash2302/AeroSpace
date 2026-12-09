import AppKit
import Common

struct ScratchpadCommand: Command {
    let args: ScratchpadCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = true

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        let name = args.name.val
        guard let scratchpad = config.scratchpads[name] else {
            return .fail(io.err("Unknown scratchpad '\(name)'. Scratchpads are defined in [scratchpad.\(name)] config table"))
        }
        let nsApp = NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == scratchpad.appId }
        guard let nsApp, let app = try? await MacApp.getOrRegister(nsApp) else {
            // Its window will be summoned once detected. See: runOnWindowDetected
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: scratchpad.appId) else {
                return .fail(io.err("Can't find app with bundle id '\(scratchpad.appId)'"))
            }
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
            return .succ
        }
        let focus = globalFocus
        if focus.windowOrNil?.app.pid == app.pid && !nsApp.isHidden { // Shown and focused => dismiss
            rememberScratchpadSize(appId: scratchpad.appId)
            nsApp.hide()
            return .succ
        }
        guard let window = app.scratchpadWindowCandidate else {
            MacApp.activateNow(nsApp) // Let the app open a window
            return .succ
        }
        await showScratchpadWindow(window, scratchpad, to: focus.workspace)
        _ = window.focusWindow()
        window.nativeFocus()
        return .succ
    }
}

extension MacApp {
    @MainActor var isScratchpadApp: Bool {
        isScratchpadBundleId(rawAppBundleId, in: config.scratchpads)
    }

    @MainActor var scratchpadWindowCandidate: MacWindow? {
        let windows = MacWindow.allWindows.filter { $0.macApp === self && $0.lifeStatus == .alive && !($0.parent is MacosPopupWindowsContainer) }
        return windows.first { $0.windowId == lastFocusedNativeWindowOpaqueId } ?? windows.first
    }
}

func isScratchpadBundleId(_ bundleId: String?, in scratchpads: [String: Scratchpad]) -> Bool {
    guard let bundleId else { return false }
    return scratchpads.values.contains { $0.appId == bundleId }
}

extension Window {
    @MainActor var scratchpad: Scratchpad? { namedScratchpad?.scratchpad }

    @MainActor var namedScratchpad: (name: String, scratchpad: Scratchpad)? {
        guard let appId = app.rawAppBundleId else { return nil }
        return config.scratchpads.first { $0.value.appId == appId }.map { ($0.key, $0.value) }
    }

    /// A hidden pop-up stays in the workspace where it was last shown, but it isn't on that workspace for the user: it's
    /// shown over whichever workspace is focused when it's summoned
    @MainActor var isHiddenPopup: Bool {
        guard scratchpad != nil else { return false }
        return switch parent {
            case is MacosHiddenAppsWindowsContainer: true
            // With automatically-unhide-macos-hidden-apps, windows of hidden apps stay where they are
            case is FloatingWindowsContainer: (app as? MacApp)?.nsApp.isHidden == true
            default: false
        }
    }
}

extension Workspace {
    /// The windows that are on the workspace for the user. See: isHiddenPopup
    @MainActor var windowsForUser: [Window] {
        allLeafWindowsRecursive.filter { !$0.isHiddenPopup }
    }

    /// No windows, or only hidden pop-ups, as the user sees it. The workspace isn't removed while it has them, though: they
    /// would have to go to another workspace, where they'd be focused or closed along with its windows
    @MainActor var isEmptyForUser: Bool {
        allLeafWindowsRecursive.allSatisfy(\.isHiddenPopup)
    }
}

/// Takes the window out of wherever it was (a workspace, or the hidden apps container) and puts it floating over `workspace`
@MainActor func moveScratchpadWindow(_ window: Window, to workspace: Workspace) {
    window.layoutReason = .standard
    window.prevTilingSlot = nil
    window.isSticky = false
    window.bindAsFloatingWindow(to: workspace)
}

@MainActor func summonScratchpadWindow(_ window: Window, _ scratchpad: Scratchpad, to workspace: Workspace) {
    forgetFloatingFill(window) // At its size again
    moveScratchpadWindow(window, to: workspace)
    let monitor = workspace.workspaceMonitorInfo
    let frame = scratchpadFrame(scratchpad, monitorVisibleRect: monitor.visibleRect)
    (window as? MacWindow)?.placeOnVisibleWorkspace(frame)
}

/// Summons the window, and shows its app if it's hidden. The app is shown only once the window is in place: macOS slides a
/// window that waits in the corner back into view when its app is shown, e.g. after a workspace switch hid it there
@MainActor func showScratchpadWindow(_ window: MacWindow, _ scratchpad: Scratchpad, to workspace: Workspace) async {
    summonScratchpadWindow(window, scratchpad, to: workspace)
    let nsApp = window.macApp.nsApp
    guard nsApp.isHidden else { return }
    // Shown anew, at its size from the config. A size chosen before it was hidden that wasn't remembered is stale
    if let (name, _) = window.namedScratchpad { popupSizesChosenByUser[name] = nil }
    await MacApp.waitForFrames(of: [window], timeout: .milliseconds(250))
    nsApp.unhide()
}

func scratchpadFrame(_ scratchpad: Scratchpad, monitorVisibleRect rect: Rect) -> Rect {
    let width = (rect.width * CGFloat(scratchpad.widthPercent) / 100).rounded()
    let height = (rect.height * CGFloat(scratchpad.heightPercent) / 100).rounded()
    return Rect(
        topLeftX: (rect.topLeftX + (rect.width - width) / 2).rounded(),
        topLeftY: (rect.topLeftY + (rect.height - height) / 2).rounded(),
        width: width,
        height: height,
    )
}

/// Takes windows of apps that just became scratchpads out of their workspaces. Apps that aren't in front are hidden
@MainActor func syncScratchpadsAfterConfigReload() {
    if isUnitTest || config.scratchpads.isEmpty { return }
    for window in MacWindow.allWindows {
        guard window.scratchpad != nil, window.lifeStatus == .alive, let workspace = window.nodeWorkspace else { continue }
        if !window.isFloating && window.windowParentCases?.kind == .tilingContainer {
            moveScratchpadWindow(window, to: workspace)
        }
        if !window.macApp.nsApp.isActive && !window.macApp.nsApp.isHidden {
            window.macApp.nsApp.hide()
        }
    }
}

/// Called when macOS focus moves to `nativeFocused`, before AeroSpace adopts the focus. Implements two scratchpad rules:
/// 1. Activating a scratchpad app in any way (app hotkey, cmd-tab, Dock) brings its window to the focused workspace,
///    instead of switching to the workspace where the window happens to be
/// 2. Focusing another app hides the scratchpad app ("click away")
@MainActor func onNativeFocusChangedForScratchpads(from prevNativeFocused: Window?, to nativeFocused: Window?) {
    if let nativeFocused, let scratchpad = nativeFocused.scratchpad {
        let workspace = globalFocus.workspace
        if !(nativeFocused.isFloating && nativeFocused.nodeWorkspace == workspace) {
            summonScratchpadWindow(nativeFocused, scratchpad, to: workspace)
        }
    }
    if let prevNativeFocused, prevNativeFocused.scratchpad != nil,
       let nativeFocused, nativeFocused.app.pid != prevNativeFocused.app.pid,
       let prevApp = prevNativeFocused.app as? MacApp, !prevApp.nsApp.isHidden
    {
        rememberScratchpadSize(appId: prevApp.rawAppBundleId)
        prevApp.nsApp.hide()
    }
}

/// The size that the user resized each pop-up to since it was summoned, in percents, by scratchpad name. Only that size is
/// remembered. A pop-up's size can differ from the config without the user choosing it, e.g. when the app keeps a minimum
/// size, or after "Fill screen". An axis is nil if the user didn't change it. `appId`: the app that the pop-up was
@MainActor private var popupSizesChosenByUser: [String: (appId: String, widthPercent: Int?, heightPercent: Int?)] = [:]

/// The size chosen for the pop-up, unless the pop-up is another app's now
@MainActor private func chosenSize(_ name: String) -> (appId: String, widthPercent: Int?, heightPercent: Int?)? {
    guard let entry = popupSizesChosenByUser[name], entry.appId == config.scratchpads[name]?.appId else { return nil }
    return entry
}

/// The user resized `window` to `size`, with `resize` (only along `width` or `height`, maybe) or the mouse
@MainActor func onWindowResizedByUser(_ window: Window, to size: CGSize, width: Bool = true, height: Bool = true) {
    guard let (name, pad) = window.namedScratchpad, let workspace = window.nodeWorkspace else { return }
    let chosen = pad.withSize(size, monitorVisibleRect: workspace.workspaceMonitorInfo.visibleRect)
    var entry = chosenSize(name) ?? (pad.appId, nil, nil)
    if width { entry.widthPercent = chosen.widthPercent }
    if height { entry.heightPercent = chosen.heightPercent }
    popupSizesChosenByUser[name] = entry
}

/// The pop-up's size from the config, with the size that the user resized it to since it was summoned
@MainActor func scratchpadWithChosenSize(_ name: String) -> Scratchpad? {
    guard var pad = config.scratchpads[name] else { return nil }
    if let chosen = chosenSize(name) {
        pad.widthPercent = chosen.widthPercent ?? pad.widthPercent
        pad.heightPercent = chosen.heightPercent ?? pad.heightPercent
    }
    return pad
}

/// The user set the pop-up's size in the config. The size that it was resized to is part of it. See: scratchpadWithChosenSize
@MainActor func forgetChosenScratchpadSize(_ name: String) {
    popupSizesChosenByUser[name] = nil
}

/// A press of the left mouse button while a pop-up is shown. If the pop-up has another size once the button goes up, the
/// user resized it: it goes back to the middle at its new size, like it's summoned
struct PopupMouseGesture {
    let number: Int
    let windowId: OpaqueWindowId
    let startSize: CGSize
}

@MainActor private var mouseGestureNumber = 0
@MainActor private var popupMouseGesture: PopupMouseGesture? = nil
/// The gesture during which the app last said that its window was resized. A size from the window server isn't enough to
/// tell: e.g. in Mission Control it's the size of the window's thumbnail
@MainActor private var lastResizeNotification: [OpaqueWindowId: Int] = [:]

/// The app says that the window was resized, by anyone
@MainActor func onWindowResizeNotification(_ window: Window) {
    lastResizeNotification[window.windowId] = mouseGestureNumber
}

/// The window's size as the app has it
@MainActor func popupAxSize(_ window: Window) async -> CGSize? {
    try? await window.getAxSize(.nonCancellable)
}

/// The size of the pop-up's window as the window server has it, right away
@MainActor func popupWindowServerSize(_ window: Window) -> CGSize? {
    guard let window = window as? MacWindow else { return nil }
    guard let nativeWindowId = window.macApp.nativeWindowId(of: window.windowId) else { return nil }
    return windowServerRectsOfUnscaledWindows([nativeWindowId])[nativeWindowId]?.size
}

/// The pop-up as it's shown over the workspace, if `window` is one
@MainActor private func shownPopup(_ window: Window?) -> Window? {
    guard let window, window.scratchpad != nil, window.isFloating, window.nodeWorkspace != nil,
          (window as? MacWindow)?.isHiddenInCorner != true, (window.app as? MacApp)?.nsApp.isHidden != true
    else { return nil }
    return window
}

@MainActor func onLeftMouseDown(size: @MainActor (Window) -> CGSize? = popupWindowServerSize) {
    mouseGestureNumber += 1
    popupMouseGesture = nil
    // The previous gesture can be finishing still
    lastResizeNotification = lastResizeNotification.filter { $0.value >= mouseGestureNumber - 1 }
    // The mouse is on the panel, e.g. on its size sliders, which resize the pop-up themselves
    if WindowPanel.shared.isShown || !TrayMenuModel.shared.isEnabled { return }
    guard let window = shownPopup(globalFocus.windowOrNil), let startSize = size(window) else { return }
    popupMouseGesture = PopupMouseGesture(number: mouseGestureNumber, windowId: window.windowId, startSize: startSize)
}

/// The gesture that the mouse button going up ends. See: finishPopupMouseGesture
@MainActor func takePopupMouseGesture() -> PopupMouseGesture? {
    defer { popupMouseGesture = nil }
    return popupMouseGesture
}

@MainActor func finishPopupMouseGesture(
    _ gesture: PopupMouseGesture,
    size: @MainActor (Window) async -> CGSize? = popupAxSize,
    delay: Duration = .milliseconds(80),
) async {
    // The app can be drawing the last step of the resize still
    if delay > .zero { try? await Task.sleep(for: delay) }
    // The app said that the window was resized since the button went down. Clicking a window in Mission Control doesn't
    // resize it, though the window server tells another size until Mission Control is gone
    guard let resizedDuring = lastResizeNotification[gesture.windowId], resizedDuring >= gesture.number else { return }
    guard TrayMenuModel.shared.isEnabled, let window = shownPopup(Window.get(byId: gesture.windowId)),
          let workspace = window.nodeWorkspace, let size = await size(window), size != gesture.startSize
    else { return } // E.g. the window was moved by its title bar, or clicked
    // Only the sides that the user dragged. The other one can be at the app's minimum size, which isn't a choice
    onWindowResizedByUser(window, to: size, width: size.width != gesture.startSize.width, height: size.height != gesture.startSize.height)
    // The user pressed the button again meanwhile, e.g. to drag the window: where it goes is up to that gesture
    if gesture.number != mouseGestureNumber { return }
    centerFloatingWindow(window, size: size, on: workspace)
}

/// Keeps the size that the user gave the pop-up of `appId`, with `resize` or the mouse, as its size in the config: it's
/// summoned at that size. Called when the pop-up is hidden, also by the app itself (cmd-h)
@MainActor func rememberScratchpadSize(appId: String?) {
    guard let (name, scratchpad) = config.scratchpads.first(where: { $0.value.appId == appId }),
          let chosen = chosenSize(name)
    else { return }
    popupSizesChosenByUser[name] = nil
    var resized = scratchpad
    resized.widthPercent = chosen.widthPercent ?? scratchpad.widthPercent
    resized.heightPercent = chosen.heightPercent ?? scratchpad.heightPercent
    if resized == scratchpad { return }
    config.scratchpads[name] = resized // Until the config is reloaded
    if isUnitTest { return }
    // Saving rewrites the whole file. That's only done unasked to a file that Settings wrote, as it is
    let model = SettingsModel.shared
    guard model.isFileWrittenBySettings() else { return }
    model.edit { doc in
        guard var pad = doc.scratchpads.first(where: { $0.name == name })?.scratchpad else { return }
        if let width = chosen.widthPercent { pad.widthPercent = width }
        if let height = chosen.heightPercent { pad.heightPercent = height }
        doc.setScratchpad(name, pad)
    }
    model.saveNow()
}

extension Scratchpad {
    /// The same pop-up at `size`, in the percents of the config. See: scratchpadFrame
    func withSize(_ size: CGSize, monitorVisibleRect rect: Rect) -> Scratchpad {
        func percent(_ length: CGFloat, of total: CGFloat) -> Int {
            min(max(Int((length / max(total, 1) * 100).rounded()), 10), 100)
        }
        var result = self
        result.widthPercent = percent(size.width, of: rect.width)
        result.heightPercent = percent(size.height, of: rect.height)
        return result
    }
}
