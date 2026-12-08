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
            if let window = focus.windowOrNil { rememberScratchpadSize(window) }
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
    @MainActor var scratchpad: Scratchpad? {
        guard let appId = app.rawAppBundleId else { return nil }
        return config.scratchpads.values.first { $0.appId == appId }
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
    popupsResizedByUser.remove(window.windowId)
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
        rememberScratchpadSize(prevNativeFocused)
        prevApp.nsApp.hide()
    }
}

/// Pop-up windows that the user resized since they were summoned. Only their size is remembered: the size that a pop-up
/// is summoned at can differ from the config without the user doing anything, e.g. when the app keeps a minimum size
@MainActor private var popupsResizedByUser: Set<OpaqueWindowId> = []

/// The user resized `window`, with `resize` or the mouse
@MainActor func onWindowResizedByUser(_ window: Window) {
    if window.scratchpad != nil { popupsResizedByUser.insert(window.windowId) }
}

/// Keeps the size that the user gave the pop-up, e.g. with `resize` or the mouse, as its size in the config: it's summoned
/// at that size. Called when the pop-up is hidden, also by the app (cmd-h), so its window may have left its workspace already
@MainActor func rememberScratchpadSize(_ window: Window) {
    guard popupsResizedByUser.remove(window.windowId) != nil,
          let window = window as? MacWindow, window.isFloating || window.parent is MacosHiddenAppsWindowsContainer,
          let workspace = window.nodeWorkspace,
          let (name, scratchpad) = config.scratchpads.first(where: { $0.value.appId == window.app.rawAppBundleId })
    else { return }
    // In the corner after a workspace switch. The window server knows where a shown window is right away
    let size = window.isHiddenInCorner
        ? window.lastFloatingSize
        : window.macApp.nativeWindowId(of: window.windowId).flatMap(windowServerRect)?.size
    guard let size else { return }
    let resized = scratchpad.withSize(size, monitorVisibleRect: workspace.workspaceMonitorInfo.visibleRect)
    if resized == scratchpad { return }
    config.scratchpads[name] = resized // Until the config is reloaded
    // Saving rewrites the whole file. That's only done unasked to a file that Settings writes anyway
    guard SettingsModel.shared.isFileWrittenBySettings() else { return }
    SettingsModel.shared.edit { doc in
        guard var pad = doc.scratchpads.first(where: { $0.name == name })?.scratchpad else { return }
        pad.widthPercent = resized.widthPercent
        pad.heightPercent = resized.heightPercent
        doc.setScratchpad(name, pad)
    }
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
