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
            markScratchpadAppLaunched(scratchpad.appId)
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
            return .succ
        }
        let focus = globalFocus
        if let kind = focusedKeptOpenPopupKind(of: app, in: focus) {
            clearTiledPopupHiddenForInvisibleWorkspace(pid: app.pid)
            let isPinned = kind == .pinned
            PopupStatusHud.shared.show(
                symbol: isPinned ? "pin.fill" : "rectangle.split.2x1",
                title: isPinned ? "\(app.displayName) is pinned open" : "\(app.displayName) is tiled",
                subtitle: isPinned ? "Press Pin again to return to pop-up" : "Float it to return to pop-up",
                on: focus.workspace.workspaceMonitorInfo,
            )
            return .succ
        }
        if let keptOpenWindow = app.keptOpenPopupWindowCandidate {
            clearSuppressedFallbackAfterPopupHide()
            guard await focusPopupWindowInPlace(keptOpenWindow, nsApp: nsApp, hideOtherPopups: true) else {
                return .fail(io.err("Failed to unhide '\(name)'"))
            }
            return .succ
        }
        if shouldDismissPopupOnShortcut(app: app, in: focus) { // Shown and focused => dismiss
            let result = hidePopupApp(app, reason: "dismissed", isExplicitDismiss: true)
            guard result.didHide else { return .fail(io.err("Failed to hide '\(name)'")) }
            updateFocusAfterDismissingPopup(workspace: focus.workspace, dismissedPid: app.pid, wasActive: result.wasActive)
            return .succ
        }
        guard let window = app.scratchpadWindowCandidate else {
            markScratchpadAppLaunched(scratchpad.appId)
            MacApp.activateNow(nsApp) // Let the app open a window
            return .succ
        }
        clearSuppressedFallbackAfterPopupHide()
        let wasHidden = app.isAppHidden
        if shouldFocusPopupWindowInPlace(window) {
            guard await focusPopupWindowInPlace(window, nsApp: nsApp, hideOtherPopups: true) else {
                return .fail(io.err("Failed to unhide '\(name)'"))
            }
            return .succ
        }
        guard await showScratchpadWindow(window, scratchpad, to: focus.workspace, activating: true) else {
            return .fail(io.err("Failed to unhide '\(name)'"))
        }
        _ = window.focusWindow()
        // Done already for an app that was hidden. See: showScratchpadWindow
        if !wasHidden {
            let (_, activePids) = hidePopups(
                otherThan: app,
                reason: "focus moved to \(window.logDescription)",
            )
            if !activePids.isEmpty {
                suppressFallbackActivationAfterPopupHide(hiddenPids: activePids, expectedFocusWindowId: window.windowId)
            }
        }
        window.nativeFocus()
        return .succ
    }
}

/// Pop-up apps that AeroSpace hid only because their tiled workspace became invisible (not dismissed by the user),
/// so switching back to that workspace restores and unhides them automatically
@MainActor private var tiledPopupAppsHiddenForInvisibleWorkspace: Set<pid_t> = []

@MainActor func markTiledPopupHiddenForInvisibleWorkspace(pid: pid_t) {
    tiledPopupAppsHiddenForInvisibleWorkspace.insert(pid)
}

@MainActor func clearTiledPopupHiddenForInvisibleWorkspace(pid: pid_t) {
    tiledPopupAppsHiddenForInvisibleWorkspace.remove(pid)
}

@MainActor func isTiledPopupHiddenForInvisibleWorkspace(pid: pid_t) -> Bool {
    tiledPopupAppsHiddenForInvisibleWorkspace.contains(pid)
}

@MainActor func resetTiledPopupHiddenForInvisibleWorkspace() {
    tiledPopupAppsHiddenForInvisibleWorkspace = []
}

/// Pop-up windows intentionally tiled by the user (`layout tiling`), so config reload preserves them while still
/// floating windows of apps that were just newly configured as pop-ups
@MainActor private var temporarilyTiledPopupWindowIds: Set<OpaqueWindowId> = []

@MainActor func markTemporarilyTiledPopup(_ windowId: OpaqueWindowId) {
    temporarilyTiledPopupWindowIds.insert(windowId)
}

@MainActor func clearTemporarilyTiledPopup(_ windowId: OpaqueWindowId) {
    temporarilyTiledPopupWindowIds.remove(windowId)
}

@MainActor func isTemporarilyTiledPopup(_ windowId: OpaqueWindowId) -> Bool {
    temporarilyTiledPopupWindowIds.contains(windowId)
}

@MainActor func resetTemporarilyTiledPopups() {
    temporarilyTiledPopupWindowIds = []
}

/// Floating rect + monitor visible area of a pop-up window right before it was temporarily tiled, so floating it back
/// restores its position and size cleanly
@MainActor private var preTilingPopupFrames: [OpaqueWindowId: (rect: Rect, area: Rect)] = [:]

@MainActor func resetPreTilingPopupFrames() {
    preTilingPopupFrames = [:]
}

@MainActor func rememberPreTilingPopupFrame(_ window: Window, in workspace: Workspace) {
    guard window.scratchpad != nil, preTilingPopupFrames[window.windowId] == nil else { return }
    if let macWindow = window as? MacWindow, let current = currentPopupFrame(macWindow) {
        preTilingPopupFrames[window.windowId] = current
    } else if let observed = window.lastObservedFloatingRect {
        preTilingPopupFrames[window.windowId] = (observed, workspace.workspaceMonitorInfo.visibleRect)
    }
}

@MainActor func takePreTilingPopupFrame(_ window: Window) -> (rect: Rect, area: Rect)? {
    preTilingPopupFrames.removeValue(forKey: window.windowId)
}

@MainActor func hasPreTilingPopupFrame(_ windowId: OpaqueWindowId) -> Bool {
    preTilingPopupFrames[windowId] != nil
}

@MainActor @discardableResult func restorePreTilingPopupFrame(_ window: Window, in workspace: Workspace) -> Bool {
    guard let saved = preTilingPopupFrames.removeValue(forKey: window.windowId) else { return false }
    let restored = keptPopupFrame(saved.rect, from: saved.area, in: workspace.workspaceMonitorInfo.visibleRect)
    if let macWindow = window as? MacWindow {
        macWindow.placeOnVisibleWorkspace(restored)
    } else {
        window.setAxFrame(restored.topLeftCorner, restored.size)
    }
    return true
}

/// Whether `pid` is both AeroSpace's focused app AND natively frontmost in macOS (so clicking a windowless app like
/// Finder/Desktop doesn't mistake stale `globalFocus` for the pop-up still being active)
@MainActor func isPopupAppEffectivelyFocused(
    pid: pid_t,
    app: any AbstractApp,
    in focus: LiveFocus = globalFocus,
    frontmostPid: pid_t? = nil,
) -> Bool {
    guard focus.windowOrNil?.app.pid == pid && !app.isAppHidden else { return false }
    if let frontmostPid { return frontmostPid == pid }
    if isUnitTest { return true }
    if let macApp = app as? MacApp, macApp.nsApp.isActive { return true }
    return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
}

enum KeptOpenPopupKind: Equatable {
    case pinned
    case tiled
}

/// If `app` is currently kept open (pinned or tiled — even via an `.invisible` native-fullscreen window on another
/// Space) AND is effectively focused, returns whether it is pinned or tiled so the scratchpad shortcut shows the
/// status HUD instead of dismissing the app
@MainActor func focusedKeptOpenPopupKind(
    of app: any AbstractApp,
    in focus: LiveFocus = globalFocus,
    frontmostPid: pid_t? = nil,
) -> KeptOpenPopupKind? {
    guard isPopupAppEffectivelyFocused(pid: app.pid, app: app, in: focus, frontmostPid: frontmostPid) else { return nil }
    if app.hasPinnedPopupWindow { return .pinned }
    if app.isPopupKeptOpenOnAnyWorkspace { return .tiled }
    return nil
}

/// Whether pressing the pop-up shortcut should dismiss (hide) `app` rather than show/focus it:
/// only when `app` is NOT temporarily kept open anywhere AND is effectively focused (both AeroSpace focus and native frontmost app)
@MainActor func shouldDismissPopupOnShortcut(
    app: any AbstractApp,
    in focus: LiveFocus = globalFocus,
    frontmostPid: pid_t? = nil,
) -> Bool {
    !app.isPopupKeptOpenOnAnyWorkspace && isPopupAppEffectivelyFocused(pid: app.pid, app: app, in: focus, frontmostPid: frontmostPid)
}

/// Whether `window` should trigger auto-unhide of its pop-up app when its workspace becomes visible again
@MainActor func shouldAutoUnhideTiledPopupOnVisibleWorkspace(_ window: Window) -> Bool {
    window.isPresentForPopupKeepOpen
        && window.nodeWorkspace?.isVisible == true
        && window.isTiledPopupHiddenForInvisibleWorkspace
}

/// PIDs of pop-up apps currently kept open (pinned anywhere, or tiled on a visible workspace), computed in one O(W) pass.
/// Non-dead windows in `MacosFullscreenWindowsContainer` count even when `.invisible` (on another macOS Space)
/// so switching Spaces and activating another app never auto-hides a kept-open fullscreen pop-up
@MainActor func keptOpenPopupPidsRightNow() -> Set<pid_t> {
    guard !config.scratchpads.isEmpty else { return [] }
    var pids: Set<pid_t> = []
    for workspace in Workspace.all {
        let isVisible = workspace.isVisible
        for window in workspace.allLeafWindowsRecursive
            where window.isPresentForPopupKeepOpen && window.scratchpad != nil && !window.app.isAppHidden
        {
            if window.isSticky || (isVisible && (window.parent is TilingContainer || window.isTemporarilyTiledPopupInNativeFullscreen)) {
                pids.insert(window.app.pid)
            }
        }
    }
    return pids
}

extension AbstractApp {
    var displayName: String {
        if let name, !name.isEmpty { return name }
        return rawAppBundleId ?? "Window"
    }

    /// Whether any present window of this pop-up app (optionally excluding `excluded`) is currently pinned (`isSticky`),
    /// including a non-dead native-fullscreen window on another macOS Space
    @MainActor func hasPinnedPopupWindow(excluding excluded: Window? = nil) -> Bool {
        guard !config.scratchpads.isEmpty, !isAppHidden else { return false }
        return Workspace.all.flatMap(\.allLeafWindowsRecursive).contains {
            $0 !== excluded && $0.app.pid == pid && $0.isPresentForPopupKeepOpen && $0.scratchpad != nil && $0.isSticky
        }
    }

    @MainActor var hasPinnedPopupWindow: Bool { hasPinnedPopupWindow(excluding: nil) }

    /// Present tiled window of this pop-up app (optionally excluding `excluded`), if any (visible, hidden only because its
    /// workspace is invisible, parked in `MacosHiddenAppsWindowsContainer` while unhiding, or in native fullscreen)
    @MainActor func tiledPopupWindow(excluding excluded: Window? = nil) -> Window? {
        guard !config.scratchpads.isEmpty else { return nil }
        return Workspace.all.flatMap(\.allLeafWindowsRecursive).first {
            $0 !== excluded && $0.app.pid == pid && $0.isPresentForPopupKeepOpen && $0.scratchpad != nil &&
                (($0.parent is TilingContainer && !isAppHidden)
                    || $0.isTiledPopupHiddenForInvisibleWorkspace
                    || $0.isTemporarilyTiledPopupInHiddenAppsContainer
                    || $0.isTemporarilyTiledPopupInNativeFullscreen)
        }
    }

    @MainActor var tiledPopupWindow: Window? { tiledPopupWindow(excluding: nil) }

    /// Whether this pop-up app should NOT be auto-hidden right now: pinned windows stay open across every workspace,
    /// and tiled windows stay open while their workspace is visible
    @MainActor var isPopupKeptOpen: Bool {
        guard !config.scratchpads.isEmpty else { return false }
        return Workspace.all.flatMap(\.allLeafWindowsRecursive).contains {
            $0.app.pid == pid && $0.isKeptOpenPopupRightNow
        }
    }

    /// Whether this pop-up app has any kept-open window (pinned, or tiled on any workspace — visible or invisible)
    @MainActor var isPopupKeptOpenOnAnyWorkspace: Bool {
        guard !config.scratchpads.isEmpty else { return false }
        return Workspace.all.flatMap(\.allLeafWindowsRecursive).contains {
            $0.app.pid == pid && $0.isPresentForPopupKeepOpen && $0.isKeptOpenPopup
        }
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

    @MainActor var pinnedPopupWindowCandidate: MacWindow? {
        guard !isAppHidden else { return nil }
        let windows = MacWindow.allWindows.filter { $0.macApp === self && $0.isPinnedPopupCandidate }
        return windows.first { $0.windowId == lastFocusedNativeWindowOpaqueId } ?? windows.first
    }

    @MainActor var tiledPopupWindowCandidate: MacWindow? {
        let windows = MacWindow.allWindows.filter { $0.macApp === self && $0.isTiledPopupCandidate }
        return windows.first { $0.windowId == lastFocusedNativeWindowOpaqueId } ?? windows.first
    }

    @MainActor var keptOpenPopupWindowCandidate: MacWindow? {
        pinnedPopupWindowCandidate ?? tiledPopupWindowCandidate
    }
}

/// Selects the active kept-open window candidate (preferring pinned windows over tiled windows, and `lastFocusedId`)
@MainActor func selectKeptOpenPopupWindow(from windows: [Window], lastFocusedId: OpaqueWindowId? = nil) -> Window? {
    let pinned = windows.filter(\.isPinnedPopupCandidate)
    if let match = pinned.first(where: { $0.windowId == lastFocusedId }) ?? pinned.first {
        return match
    }
    let tiled = windows.filter(\.isTiledPopupCandidate)
    return tiled.first(where: { $0.windowId == lastFocusedId }) ?? tiled.first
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

    /// Whether `self` is a tiled pop-up currently hidden only because its workspace is invisible
    /// (works under both `automatically-unhide-macos-hidden-apps = true` and `false`, including native fullscreen)
    @MainActor var isTiledPopupHiddenForInvisibleWorkspace: Bool {
        guard scratchpad != nil, app.isAppHidden,
              tiledPopupAppsHiddenForInvisibleWorkspace.contains(app.pid)
        else { return false }
        if parent is TilingContainer { return true }
        if isTemporarilyTiledPopupInFullscreenContainer { return true }
        if parent is MacosHiddenAppsWindowsContainer, case .macos(prevParentKind: .tilingContainer) = layoutReason {
            return true
        }
        return false
    }

    /// Whether `self` is an intentionally tiled pop-up currently parked in `MacosHiddenAppsWindowsContainer`
    /// (e.g. while `syncWindowsOfApp(isHidden: false)` is still catching up after a Dock reactivation)
    @MainActor var isTemporarilyTiledPopupInHiddenAppsContainer: Bool {
        guard scratchpad != nil, parent is MacosHiddenAppsWindowsContainer else { return false }
        return isTemporarilyTiledPopup(windowId)
    }

    /// Whether `self` is an intentionally tiled pop-up currently in `MacosFullscreenWindowsContainer` (hidden or visible)
    @MainActor var isTemporarilyTiledPopupInFullscreenContainer: Bool {
        guard scratchpad != nil, parent is MacosFullscreenWindowsContainer else { return false }
        return isTemporarilyTiledPopup(windowId)
    }

    /// Whether `self` is an intentionally tiled pop-up currently visible in macOS native fullscreen
    @MainActor var isTemporarilyTiledPopupInNativeFullscreen: Bool {
        !app.isAppHidden && isTemporarilyTiledPopupInFullscreenContainer
    }

    /// Whether `self` is a valid pinned pop-up candidate for shortcut / focus-app keep-open handling
    /// (includes pinned windows currently in macOS native fullscreen so the shortcut shows the pinned HUD instead of hiding)
    @MainActor var isPinnedPopupCandidate: Bool {
        lifeStatus == .alive && scratchpad != nil && !app.isAppHidden && isSticky &&
            !(parent is MacosPopupWindowsContainer) && !(parent is MacosMinimizedWindowsContainer)
    }

    /// Whether `self` is a valid tiled pop-up candidate for shortcut / focus-app keep-open handling
    @MainActor var isTiledPopupCandidate: Bool {
        lifeStatus == .alive && scratchpad != nil &&
            ((parent is TilingContainer && !app.isAppHidden)
                || isTiledPopupHiddenForInvisibleWorkspace
                || isTemporarilyTiledPopupInHiddenAppsContainer
                || isTemporarilyTiledPopupInNativeFullscreen)
    }

    /// A pop-up window that is currently kept open temporarily — either pinned (`isSticky`) across workspaces,
    /// or tiled into a workspace's tiling container (including while temporarily in macOS native fullscreen)
    @MainActor var isKeptOpenPopup: Bool {
        guard scratchpad != nil else { return false }
        if isTiledPopupHiddenForInvisibleWorkspace { return true }
        guard !app.isAppHidden else { return false }
        return isSticky || parent is TilingContainer || isTemporarilyTiledPopupInNativeFullscreen
    }

    /// Whether `self` counts as present for pop-up keep-open tracking (alive, or a non-dead kept-open window —
    /// pinned, intentionally tiled, or native-fullscreen — currently `.invisible` on another macOS Space)
    @MainActor var isPresentForPopupKeepOpen: Bool {
        lifeStatus == .alive || (
            lifeStatus == .invisible && (
                isSticky
                    || isTemporarilyTiledPopup(windowId)
                    || parent is MacosFullscreenWindowsContainer
            )
        )
    }

    /// A pop-up window that must NOT be auto-hidden right now when focus moves to another app
    @MainActor var isKeptOpenPopupRightNow: Bool {
        guard scratchpad != nil, isPresentForPopupKeepOpen, !app.isAppHidden else { return false }
        if isSticky { return true }
        return (parent is TilingContainer || isTemporarilyTiledPopupInNativeFullscreen) && nodeWorkspace?.isVisible == true
    }

    /// A hidden pop-up stays in the workspace where it was last shown, but it isn't on that workspace for the user: it's
    /// shown over whichever workspace is focused when it's summoned
    @MainActor var isHiddenPopup: Bool {
        guard scratchpad != nil else { return false }
        return switch parent {
            case is MacosHiddenAppsWindowsContainer: !isTiledPopupHiddenForInvisibleWorkspace
            // With automatically-unhide-macos-hidden-apps, windows of hidden apps stay in their workspace container
            // (floating or manually tiled). A tiled pop-up hidden only because its workspace is invisible still
            // belongs to that workspace and unhides automatically when the workspace becomes visible again
            case is FloatingWindowsContainer: app.isAppHidden
            case is TilingContainer, is MacosFullscreenWindowsContainer: app.isAppHidden && !isTiledPopupHiddenForInvisibleWorkspace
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
    window.isFullscreen = false
    window.bindAsFloatingWindow(to: workspace)
}

/// Where a summoned pop-up goes
enum PopupFrame {
    /// Where it was when it was hidden, at the size it had: the user may have moved or resized it
    case kept
    /// In the middle of the monitor, at its size from the config, e.g. a new window
    case configured
    /// Where it was, at its size from the config, around its middle, e.g. once the size is changed in the window panel
    case resized
}

/// Other non-minimized, non-fullscreen windows of the same pop-up app. Since macOS shows and hides apps as a whole,
/// keeping all of a pop-up app's windows on the same workspace ensures siblings aren't left behind on an invisible
/// workspace when the app unhides
@MainActor func siblingScratchpadWindows(of window: Window) -> [Window] {
    Workspace.all
        .flatMap(\.allLeafWindowsRecursive)
        .filter {
            $0 !== window &&
                $0.app.pid == window.app.pid &&
                $0.lifeStatus == .alive &&
                !($0.parent is MacosPopupWindowsContainer) &&
                !($0.parent is MacosFullscreenWindowsContainer)
        }
}

/// Moves a pinned pop-up window (and any non-minimized, non-fullscreen siblings of the same app) to `workspace`
/// while preserving `isSticky = true`
@MainActor func bindPinnedPopupToWorkspace(_ window: Window, to workspace: Workspace) {
    for sibling in siblingScratchpadWindows(of: window) {
        if sibling.nodeWorkspace != workspace || !sibling.isFloating {
            sibling.layoutReason = .standard
            sibling.prevTilingSlot = nil
            sibling.bindAsFloatingWindow(to: workspace)
        }
        sibling.isSticky = true
    }
    if window.nodeWorkspace != workspace || !window.isFloating {
        window.layoutReason = .standard
        window.prevTilingSlot = nil
        window.bindAsFloatingWindow(to: workspace)
    }
    window.isSticky = true
}

/// Ensures a pop-up window parked in a macOS native container (hidden, minimized, fullscreen) will return as floating
/// rather than tiling when it leaves that container
@MainActor func normalizeUnconventionalPopupReturnLayout(_ window: Window) {
    switch window.layoutReason {
        case .standard:
            if window.parent is MacosFullscreenWindowsContainer
                || window.parent is MacosMinimizedWindowsContainer
                || window.parent is MacosHiddenAppsWindowsContainer
            {
                window.layoutReason = .macos(prevParentKind: .floatingWindowsContainer)
            }
        case .macos(let prevParentKind):
            switch prevParentKind {
                case .tilingContainer, .macosFullscreenWindowsContainer, .macosMinimizedWindowsContainer, .macosHiddenAppsWindowsContainer:
                    window.layoutReason = .macos(prevParentKind: .floatingWindowsContainer)
                case .floatingWindowsContainer, .macosPopupWindowsContainer:
                    break
            }
    }
    window.prevTilingSlot = nil
}

/// Drops temporary pin/tile state from `window`. When `restoreFrameNow` is true (window stays visible on screen),
/// applies its saved pre-tiling frame immediately; otherwise preserves `preTilingPopupFrames` for the next summon
@MainActor private func resetTemporaryKeepOpenState(_ window: Window, restoreFrameNow: Bool) {
    clearTemporarilyTiledPopup(window.windowId)
    window.isSticky = false
    if window.parent is TilingContainer, let workspace = window.nodeWorkspace {
        let prevMru = workspace.mostRecentWindowInMruOrder
        window.isFullscreen = false
        window.bindAsFloatingWindow(to: workspace)
        if restoreFrameNow {
            if !restorePreTilingPopupFrame(window, in: workspace), let size = window.lastFloatingSize {
                window.setAxFrame(nil, size)
            }
        }
        if let prevMru, prevMru !== window, prevMru.nodeWorkspace == workspace {
            prevMru.markAsMostRecentChild()
        }
    } else if window.parent is MacosHiddenAppsWindowsContainer || window.parent is MacosFullscreenWindowsContainer {
        normalizeUnconventionalPopupReturnLayout(window)
    }
}

/// Clears temporary pin/tile state on minimized windows of `pid` without unminimizing them
@MainActor func resetMinimizedPopupWindows(pid: pid_t, clearTilingLayout: Bool) {
    for window in macosMinimizedWindowsContainer.children.filterIsInstance(of: Window.self)
        where window.app.pid == pid && window.lifeStatus != .dead && window.scratchpad != nil
    {
        window.isSticky = false
        if clearTilingLayout {
            clearTemporarilyTiledPopup(window.windowId)
            normalizeUnconventionalPopupReturnLayout(window)
        }
    }
}

/// Clears `isSticky` on every non-dead window of `pid` (including minimized, native-fullscreen, and `.invisible`
/// windows on other macOS Spaces) without moving, unminimizing, or disturbing them
@MainActor func clearStickyOnAllPopupWindows(pid: pid_t, excluding excluded: Window? = nil) {
    for window in Workspace.all.flatMap(\.allLeafWindowsRecursive)
        where window !== excluded && window.app.pid == pid && window.lifeStatus != .dead && window.scratchpad != nil
    {
        window.isSticky = false
    }
    for window in macosMinimizedWindowsContainer.children.filterIsInstance(of: Window.self)
        where window !== excluded && window.app.pid == pid && window.lifeStatus != .dead && window.scratchpad != nil
    {
        window.isSticky = false
    }
}

/// Updates temporary pin/tile state on native-fullscreen windows of `pid` without moving them out of fullscreen
@MainActor func resetFullscreenPopupWindows(pid: pid_t, clearSticky: Bool, clearTilingLayout: Bool) {
    for window in Workspace.all.flatMap(\.allLeafWindowsRecursive)
        where window.app.pid == pid && window.lifeStatus != .dead && window.scratchpad != nil
            && window.parent is MacosFullscreenWindowsContainer
    {
        if clearSticky { window.isSticky = false }
        if clearTilingLayout {
            clearTemporarilyTiledPopup(window.windowId)
            normalizeUnconventionalPopupReturnLayout(window)
        }
    }
}

/// Whether `focus-app` / `scratchpad` should focus `window` in place instead of summoning it as a floating pop-up
/// (true for kept-open pop-ups, windows in macOS native fullscreen, parked tiles in `MacosHiddenAppsWindowsContainer`,
/// and minimized pinned or intentionally tiled pop-ups)
@MainActor func shouldFocusPopupWindowInPlace(_ window: Window) -> Bool {
    window.isKeptOpenPopup
        || window.app.isPopupKeptOpenOnAnyWorkspace
        || window.parent is MacosFullscreenWindowsContainer
        || window.isTemporarilyTiledPopupInHiddenAppsContainer
        || (window.parent is MacosMinimizedWindowsContainer && (window.isSticky || isTemporarilyTiledPopup(window.windowId)))
}

/// Focuses a kept-open, natively fullscreen, parked-tiled, or minimized kept-open pop-up window in place without
/// summoning/floating it. Unhides the app if hidden, restores hidden-container windows when needed, and requests AX
/// unminimize (leaving parent & saved tiling slot intact for `normalizeLayoutReason`) when minimized.
/// Returns `false` if unhiding fails
@MainActor func focusPopupWindowInPlace(
    _ window: Window,
    nsApp: NSRunningApplication? = nil,
    hideOtherPopups: Bool = false,
) async -> Bool {
    let app = window.app
    clearTiledPopupHiddenForInvisibleWorkspace(pid: app.pid)
    if app.isAppHidden {
        guard app.unhideApp() else { return false }
        if !config.automaticallyUnhideMacosHiddenApps {
            try? await syncWindowsOfApp(pid: app.pid, isHidden: false)
        }
    } else if !config.automaticallyUnhideMacosHiddenApps && window.parent is MacosHiddenAppsWindowsContainer {
        try? await syncWindowsOfApp(pid: app.pid, isHidden: false)
    }
    if window.parent is MacosMinimizedWindowsContainer {
        window.setNativeMinimized(false)
        if hideOtherPopups, let macApp = app as? MacApp {
            let (_, activePids) = hidePopups(
                otherThan: macApp,
                reason: "focus moved to \(window.logDescription)",
            )
            if !activePids.isEmpty {
                suppressFallbackActivationAfterPopupHide(hiddenPids: activePids, expectedFocusWindowId: window.windowId)
            }
        }
        if let nsApp {
            MacApp.activateNow(nsApp)
        } else {
            window.nativeFocus()
        }
        return true
    }
    if window.isSticky && !(window.parent is MacosFullscreenWindowsContainer) && window.nodeWorkspace?.isVisible != true {
        bindPinnedPopupToWorkspace(window, to: globalFocus.workspace)
    }
    let focusBefore = globalFocus.windowOrNil
    let workspaceBefore = globalFocus.workspace
    _ = window.focusWindow()
    if hideOtherPopups, let macApp = app as? MacApp,
       window.nodeWorkspace == workspaceBefore || window.parent is MacosFullscreenWindowsContainer
    {
        let (_, activePids) = hidePopups(
            otherThan: macApp,
            reason: "focus moved to \(window.logDescription)",
        )
        if !activePids.isEmpty {
            suppressFallbackActivationAfterPopupHide(hiddenPids: activePids, expectedFocusWindowId: window.windowId)
        }
    }
    if focusBefore == globalFocus.windowOrNil && nsApp?.isActive != true {
        window.nativeFocus()
    }
    return true
}

/// If `app` has live pop-up siblings on any workspace while no longer kept open and not effectively focused, hides it
/// right away (used when the last kept-open window closes or is minimized in the background)
@MainActor func hideRemainingPopupSiblingsIfInactive(app: any AbstractApp, reason: String) {
    guard !app.isAppHidden else { return }
    let hasLiveSiblings = Workspace.all.flatMap(\.allLeafWindowsRecursive).contains {
        $0.app.pid == app.pid && $0.lifeStatus == .alive && $0.scratchpad != nil
    }
    if hasLiveSiblings {
        hidePopupAppIfInactive(app, reason: reason)
    }
}

/// Cleans up temporary tile state for a closed pop-up window and, if it was the app's last kept-open window while
/// another app is focused, hides any remaining live pop-up siblings right away
@MainActor func recheckPopupKeepOpenAfterWindowRemoved(
    windowId: OpaqueWindowId,
    app: any AbstractApp,
    wasKeptOpenPopup: Bool,
) {
    clearTemporarilyTiledPopup(windowId)
    _ = preTilingPopupFrames.removeValue(forKey: windowId)
    guard wasKeptOpenPopup else { return }
    hideRemainingPopupSiblingsIfInactive(app: app, reason: "last kept-open window closed")
}

/// Hides a pop-up app right away if it is no longer kept open on a visible workspace and is not effectively focused
/// (e.g. after `sticky off --window-id`, `layout floating --window-id`, or "Return to Pop-up" while another app is active).
/// Set `isExplicitDismiss: true` only when the user explicitly ended ALL keep-open state for the app; otherwise
/// `hidePopupApp` preserves the invisible-workspace restore marker if another tile still lives on an invisible workspace
@MainActor func hidePopupAppIfInactive(
    _ app: any AbstractApp,
    reason: String,
    isExplicitDismiss: Bool = false,
    frontmostPid: pid_t? = nil,
) {
    guard !app.isAppHidden,
          !app.isPopupKeptOpen,
          !isPopupAppEffectivelyFocused(pid: app.pid, app: app, frontmostPid: frontmostPid)
    else { return }
    if let macApp = app as? MacApp {
        _ = hidePopupApp(macApp, reason: reason, isExplicitDismiss: isExplicitDismiss)
    } else {
        if !isExplicitDismiss && shouldPreserveTiledPopupAcrossAutomaticHide(of: app) {
            markTiledPopupHiddenForInvisibleWorkspace(pid: app.pid)
        } else {
            clearTiledPopupHiddenForInvisibleWorkspace(pid: app.pid)
        }
        _ = app.hideApp()
    }
}

/// Returns a temporarily kept-open pop-up app (pinned or tiled) back to normal pop-up mode without editing config.
/// If another app is currently active (including windowless apps like Finder/Desktop), hides the pop-up right away
@MainActor func returnKeptOpenPopupToPopupMode(pid: pid_t, frontmostPid: pid_t? = nil) {
    clearTiledPopupHiddenForInvisibleWorkspace(pid: pid)
    resetMinimizedPopupWindows(pid: pid, clearTilingLayout: true)
    let windows = Workspace.all
        .flatMap(\.allLeafWindowsRecursive)
        .filter { $0.app.pid == pid && $0.lifeStatus != .dead && $0.scratchpad != nil }
    guard !windows.isEmpty else { return }
    let app = windows[0].app
    let staysVisible = isPopupAppEffectivelyFocused(pid: pid, app: app, frontmostPid: frontmostPid)
    for window in windows {
        resetTemporaryKeepOpenState(window, restoreFrameNow: staysVisible && window.lifeStatus == .alive)
    }
    eventLog("Pop-up \(app.displayName) returned to pop-up mode")
    if !staysVisible {
        hidePopupAppIfInactive(app, reason: "returned to pop-up", isExplicitDismiss: true, frontmostPid: frontmostPid)
    } else {
        PopupStatusHud.shared.show(
            symbol: "rectangle.center.inset.filled",
            title: "\(app.displayName) back to pop-up",
            subtitle: "Auto-hides when you switch away",
            on: globalFocus.workspace.workspaceMonitorInfo,
        )
    }
}

/// Resizes `window` to match updated pop-up config `pad` from Window Panel without cancelling temporary keep-open state
/// or disturbing sibling windows:
/// - Tiled pop-ups keep their tile intact and update their saved pre-tiling frame for when they float back
/// - Floating pop-ups (normal, pinned, or floating sibling of a tiled window) resize in place without moving siblings
@MainActor func resizeScratchpadWindowInPlace(_ window: Window, to pad: Scratchpad, in workspace: Workspace) {
    let area = workspace.workspaceMonitorInfo.visibleRect
    let configured = scratchpadFrame(pad, monitorVisibleRect: area)
    if window.parent is TilingContainer || window.isTemporarilyTiledPopupInFullscreenContainer {
        if let saved = preTilingPopupFrames[window.windowId] {
            let kept = keptPopupFrame(saved.rect, from: saved.area, in: area)
            preTilingPopupFrames[window.windowId] = (resizedPopupFrame(kept, to: configured.size, in: area), area)
        } else {
            preTilingPopupFrames[window.windowId] = (configured, area)
        }
        return
    }
    if let name = window.namedScratchpad?.name {
        popupConfigSizes[window.windowId] = (name, pad.appId, pad.widthPercent, pad.heightPercent)
    }
    let current: (rect: Rect, area: Rect)? = (window as? MacWindow).flatMap(currentPopupFrame)
        ?? window.lastObservedFloatingRect.map { ($0, area) }
    let rect = current.map { resizedPopupFrame(keptPopupFrame($0.rect, from: $0.area, in: area), to: configured.size, in: area) }
        ?? configured
    forgetFloatingFill(window)
    if let macWindow = window as? MacWindow {
        macWindow.placeOnVisibleWorkspace(rect)
    } else {
        window.setAxFrame(rect.topLeftCorner, rect.size)
    }
}

/// Moves non-minimized, non-fullscreen sibling windows of `window`'s pop-up app to `workspace` so macOS's app-wide
/// show/hide never leaves a sibling behind on an invisible workspace
@MainActor func moveSiblingScratchpadWindows(
    of window: Window,
    _ scratchpad: Scratchpad,
    to workspace: Workspace,
    reposition: Bool = true,
    keepSticky: Bool = false,
    preserveTiledSiblings: Bool = false,
) {
    let name = window.namedScratchpad?.name
    let area = workspace.workspaceMonitorInfo.visibleRect
    let configured = scratchpadFrame(scratchpad, monitorVisibleRect: area)
    for sibling in siblingScratchpadWindows(of: window) {
        if preserveTiledSiblings && sibling.parent is TilingContainer && isTemporarilyTiledPopup(sibling.windowId) {
            // Keep intentionally tiled siblings tiled on the destination workspace instead of floating them
            if sibling.nodeWorkspace != workspace {
                sibling.bind(to: workspace.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
            }
            continue
        }
        if preserveTiledSiblings && sibling.parent is MacosHiddenAppsWindowsContainer {
            // Keep parked siblings in the destination workspace's hidden-apps container regardless of the app-wide
            // hidden flag (e.g. if macOS already marked the app unhidden before syncWindowsOfApp catches up) so
            // their saved tiling/floating return layout and tile intent remain intact
            if sibling.nodeWorkspace != workspace {
                sibling.prevTilingSlot = nil
                sibling.bind(to: workspace.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
            }
            continue
        }
        clearTemporarilyTiledPopup(sibling.windowId)
        let wasTiled = sibling.parent is TilingContainer
        let savedPreTiling = reposition ? takePreTilingPopupFrame(sibling) : nil
        let siblingCurrent = reposition ? (savedPreTiling ?? (sibling as? MacWindow).flatMap(currentPopupFrame)) : nil
        let wasHiddenInCorner = (sibling as? MacWindow)?.isHiddenInCorner == true
        if sibling.nodeWorkspace != workspace || !sibling.isFloating {
            moveScratchpadWindow(sibling, to: workspace)
        }
        if keepSticky { sibling.isSticky = true }
        if let name, popupConfigSizes[sibling.windowId] == nil {
            popupConfigSizes[sibling.windowId] = (name, scratchpad.appId, scratchpad.widthPercent, scratchpad.heightPercent)
        }
        if reposition {
            if let savedPreTiling {
                let rect = keptPopupFrame(savedPreTiling.rect, from: savedPreTiling.area, in: area)
                if let siblingMac = sibling as? MacWindow {
                    siblingMac.placeOnVisibleWorkspace(rect)
                } else {
                    sibling.setAxFrame(rect.topLeftCorner, rect.size)
                }
            } else if let siblingMac = sibling as? MacWindow {
                if let siblingCurrent,
                   wasHiddenInCorner || siblingCurrent.area.topLeftCorner != area.topLeftCorner || siblingCurrent.area.size != area.size
                {
                    siblingMac.placeOnVisibleWorkspace(keptPopupFrame(siblingCurrent.rect, from: siblingCurrent.area, in: area))
                } else if wasHiddenInCorner || wasTiled {
                    siblingMac.placeOnVisibleWorkspace(configured)
                }
            }
        }
    }
}

/// Takes the pop-up's window (and any non-minimized sibling windows of the same app) to the focused workspace,
/// see: PopupFrame. A window whose frame isn't known goes to the middle at its size from the config
@MainActor func summonScratchpadWindow(_ window: Window, _ scratchpad: Scratchpad, to workspace: Workspace, frame asked: PopupFrame = .kept) {
    clearTiledPopupHiddenForInvisibleWorkspace(pid: window.app.pid)
    clearTemporarilyTiledPopup(window.windowId)
    let name = window.namedScratchpad?.name
    let resolvedFrame = popupFrameToShow(window, name, scratchpad, asked: asked)
    forgetStalePopupWindows()
    if let name { popupConfigSizes[window.windowId] = (name, scratchpad.appId, scratchpad.widthPercent, scratchpad.heightPercent) }
    // Read before the window leaves its workspace: a window that waits in a corner comes back relative to its monitor.
    // If the window was temporarily tiled and hidden before being floated back, consume its saved pre-tiling frame
    let savedPreTiling = takePreTilingPopupFrame(window)
    let frame: PopupFrame = (resolvedFrame == .configured && asked == .kept && savedPreTiling != nil) ? .kept : resolvedFrame
    let current = frame == .configured ? nil : (savedPreTiling ?? (window as? MacWindow).flatMap(currentPopupFrame))
    let area = workspace.workspaceMonitorInfo.visibleRect
    let configured = scratchpadFrame(scratchpad, monitorVisibleRect: area)
    let rect: Rect = switch (frame, current) {
        case (.kept, let current?): keptPopupFrame(current.rect, from: current.area, in: area)
        case (.resized, let current?): resizedPopupFrame(keptPopupFrame(current.rect, from: current.area, in: area), to: configured.size, in: area)
        default: configured
    }
    eventLog("Pop-up \(window.logDescription) shown \(frame) at \(rect.logDescription), was at \(current?.rect.logDescription ?? "an unknown place")")
    // Back at the size it had, a pop-up that filled the screen still does
    if frame != .kept || current == nil { forgetFloatingFill(window) }
    // Move siblings first so `window` stays the most recent child of `workspace.floatingWindowsContainer`
    moveSiblingScratchpadWindows(of: window, scratchpad, to: workspace)
    moveScratchpadWindow(window, to: workspace)
    if let macWindow = window as? MacWindow {
        macWindow.placeOnVisibleWorkspace(rect)
    } else {
        window.setAxFrame(rect.topLeftCorner, rect.size)
    }
}

/// The pop-up that each window was last shown as, and its size from the config then, by window
@MainActor private var popupConfigSizes: [OpaqueWindowId: (name: String, appId: String, width: Int, height: Int)] = [:]

/// Where the window is shown, when `asked` to keep its frame. A window that wasn't shown as this pop-up yet, e.g. of an app
/// that was just made a pop-up in Settings, goes to the middle at its size from the config. If the size was set since it
/// was last shown, e.g. in Settings or in the config file, it's shown at that size
@MainActor func popupFrameToShow(_ window: Window, _ name: String?, _ scratchpad: Scratchpad, asked: PopupFrame) -> PopupFrame {
    guard asked == .kept, let name else { return asked }
    guard let last = popupConfigSizes[window.windowId], last.name == name, last.appId == scratchpad.appId else { return .configured }
    return (last.width, last.height) == (scratchpad.widthPercent, scratchpad.heightPercent) ? .kept : .resized
}

/// Forgets the windows of apps that aren't pop-ups anymore, and windows that are gone
@MainActor func forgetStalePopupWindows() {
    popupConfigSizes = popupConfigSizes.filter { windowId, last in
        Window.get(byId: windowId) != nil && config.scratchpads[last.name]?.appId == last.appId
    }
    preTilingPopupFrames = preTilingPopupFrames.filter { windowId, _ in
        Window.get(byId: windowId)?.scratchpad != nil
    }
    temporarilyTiledPopupWindowIds = temporarilyTiledPopupWindowIds.filter { windowId in
        Window.get(byId: windowId)?.scratchpad != nil
    }
}

/// Where the pop-up's window is now, or comes back to from the corner, and the visible area of its monitor. Nil for a window
/// that isn't floating, e.g. a tiled window of an app that just became a pop-up
@MainActor private func currentPopupFrame(_ window: MacWindow) -> (rect: Rect, area: Rect)? {
    if window.parent is TilingContainer { return nil }
    if window.isHiddenInCorner {
        guard let monitor = window.nodeWorkspace?.workspaceMonitorInfo,
              let rect = window.floatingFrameAfterUnhide(monitorRect: monitor.rect)
        else { return nil }
        return (rect, monitor.visibleRect)
    }
    // Also while its app is hidden. Not while Mission Control shows thumbnails
    guard let nativeWindowId = window.macApp.nativeWindowId(of: window.windowId),
          let rect = windowServerRectsOfUnscaledWindows([nativeWindowId])[nativeWindowId]
    else { return nil }
    return (rect, rect.center.monitorApproximation.visibleRect)
}

/// `rect` on a monitor whose visible area is `source`, at the same place relative to `area`, and inside it
func keptPopupFrame(_ rect: Rect, from source: Rect, in area: Rect) -> Rect {
    let moved = source.topLeftCorner == area.topLeftCorner && source.size == area.size
        ? rect
        : RelativeRect(rect, in: source).toAbsolute(in: area)
    let width = min(moved.width.rounded(), area.width)
    let height = min(moved.height.rounded(), area.height)
    return Rect(
        topLeftX: moved.topLeftX.coerce(in: area.minX ... max(area.minX, area.maxX - width)).rounded(),
        topLeftY: moved.topLeftY.coerce(in: area.minY ... max(area.minY, area.maxY - height)).rounded(),
        width: width,
        height: height,
    )
}

/// `rect` at `size`, around its middle, inside `area`
func resizedPopupFrame(_ rect: Rect, to size: CGSize, in area: Rect) -> Rect {
    let center = rect.center
    return keptPopupFrame(
        Rect(topLeftX: center.x - size.width / 2, topLeftY: center.y - size.height / 2, width: size.width, height: size.height),
        from: area,
        in: area,
    )
}

/// Summons the window, and shows its app if it's hidden. The app is shown only once the window is in place: macOS slides a
/// window that waits in the corner back into view when its app is shown, e.g. after a workspace switch hid it there.
/// `activating`: the app is activated, and another pop-up that is shown goes away at once. See: hidePopups
@MainActor @discardableResult func showScratchpadWindow(_ window: MacWindow, _ scratchpad: Scratchpad, to workspace: Workspace, activating: Bool = false) async -> Bool {
    summonScratchpadWindow(window, scratchpad, to: workspace)
    let app = window.macApp
    let nsApp = app.nsApp
    guard app.isAppHidden else { return true }
    // Shown anew, at its size from the config. A size chosen before it was hidden that wasn't remembered is stale
    if let (name, _) = window.namedScratchpad { popupSizesChosenByUser[name] = nil }
    let windowsToWaitFor = [window] + siblingScratchpadWindows(of: window).compactMap { $0 as? MacWindow }
    await MacApp.waitForFrames(of: windowsToWaitFor, timeout: .milliseconds(250))
    guard app.unhideApp() else { return false }
    if activating {
        // An app hides at once while it's active, and takes a while once another app is activated: e.g. Microsoft Edge or
        // WhatsApp stay in sight for more than 100 ms. So the other pop-up is hidden before this app is activated, right
        // after: macOS would activate yet another app meanwhile otherwise. This app is shown first, so that the screen
        // doesn't show what's behind them for a moment
        let (hidAny, activePids) = hidePopups(
            otherThan: app,
            reason: "focus moved to \(window.logDescription)",
        )
        if !activePids.isEmpty {
            suppressFallbackActivationAfterPopupHide(hiddenPids: activePids, expectedFocusWindowId: window.windowId)
        }
        if hidAny { MacApp.activateNow(nsApp) }
    }
    return true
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

/// Takes windows of apps that just became scratchpads out of their workspaces. Apps that aren't in front are hidden.
/// Normalizes newly configured apps (clearing inherited pins, floating alive or invisible tiles, and normalizing
/// unconventional return layouts) before computing keep-open exemptions, while preserving intentional keep-open state
/// for apps that were already scratchpads before reload
@MainActor func floatNewlyConfiguredScratchpadTiles(_ windows: [Window], previousScratchpadAppIds: Set<String> = []) {
    for window in windows {
        guard window.scratchpad != nil, window.lifeStatus != .dead else { continue }
        let wasAlreadyScratchpad = window.app.rawAppBundleId.map { previousScratchpadAppIds.contains($0) } ?? false
        if wasAlreadyScratchpad && (window.isSticky || isTemporarilyTiledPopup(window.windowId)) {
            continue
        }
        window.isSticky = false
        clearTemporarilyTiledPopup(window.windowId)
        if window.parent is MacosHiddenAppsWindowsContainer
            || window.parent is MacosMinimizedWindowsContainer
            || window.parent is MacosFullscreenWindowsContainer
        {
            normalizeUnconventionalPopupReturnLayout(window)
            continue
        }
        if !window.isFloating, window.windowParentCases?.kind == .tilingContainer, let workspace = window.nodeWorkspace {
            moveScratchpadWindow(window, to: workspace)
        }
    }
}

@MainActor func syncScratchpadsAfterConfigReload(previousScratchpadAppIds: Set<String> = []) {
    forgetStalePopupWindows()
    if isUnitTest || config.scratchpads.isEmpty { return }
    let windows = MacWindow.allWindows
    floatNewlyConfiguredScratchpadTiles(windows, previousScratchpadAppIds: previousScratchpadAppIds)
    let keptOpenPids = keptOpenPopupPidsRightNow()
    for window in windows {
        guard window.scratchpad != nil, window.lifeStatus == .alive, window.nodeWorkspace != nil else { continue }
        if !window.macApp.nsApp.isActive && !window.macApp.isAppHidden && !keptOpenPids.contains(window.macApp.pid) {
            _ = hidePopupApp(window.macApp, reason: "config reloaded")
        }
    }
}

/// Pop-up apps that the user just asked AeroSpace to launch, so their windows aren't hidden if they appear before
/// macOS marks the app active. Kept across all windows restored during launch until hidden or expired. See: runOnWindowDetected
@MainActor private var recentlyLaunchedScratchpadApps: [String: ContinuousClock.Instant] = [:]

@MainActor func markScratchpadAppLaunched(_ appId: String, now: ContinuousClock.Instant = .now) {
    recentlyLaunchedScratchpadApps[appId] = now
}

@MainActor func clearRecentlyLaunchedScratchpadApp(_ appId: String?) {
    guard let appId else { return }
    recentlyLaunchedScratchpadApps.removeValue(forKey: appId)
}

@MainActor func isRecentlyLaunchedScratchpadApp(_ appId: String?, now: ContinuousClock.Instant = .now) -> Bool {
    guard let appId, let launchedAt = recentlyLaunchedScratchpadApps[appId] else { return false }
    if launchedAt.duration(to: now) < .seconds(10) { return true }
    recentlyLaunchedScratchpadApps.removeValue(forKey: appId)
    return false
}

/// Whether a newly detected pop-up window should be hidden: e.g. at startup, or when the app auto-updated and
/// relaunched in the background while the user was working in another app
func shouldHideDetectedPopup(isStartup: Bool, isActive: Bool, wasJustLaunched: Bool) -> Bool {
    !isActive && (isStartup || !wasJustLaunched)
}

/// Resolves the intended focus on `workspace` after hiding a pop-up and installs fallback suppression if it was active,
/// so macOS's automatic fallback activation cannot bounce focus back to another workspace
@MainActor @discardableResult func updateFocusAfterDismissingPopup(
    workspace: Workspace,
    dismissedPid: pid_t,
    wasActive: Bool,
    now: ContinuousClock.Instant = .now,
) -> LiveFocus {
    let nextFocus = workspace.toLiveFocus()
    _ = setFocus(to: nextFocus)
    if wasActive {
        suppressFallbackActivationAfterPopupHide(
            hiddenPids: [dismissedPid],
            expectedFocusWindowId: nextFocus.windowOrNil?.windowId,
            now: now,
        )
    }
    return nextFocus
}

/// Handles a native app hide (e.g. Cmd-H) of a pop-up before the observer session samples native focus.
/// Does not reinstall suppression for hides that AeroSpace already performed
@MainActor @discardableResult func handleNativePopupHide(
    pid: pid_t,
    focusedWorkspace: Workspace?,
    wasAlreadyHiddenByAeroSpace: Bool,
    now: ContinuousClock.Instant = .now,
) -> LiveFocus? {
    clearCachedNativeFocus(forPid: pid)
    guard !wasAlreadyHiddenByAeroSpace else { return nil }
    // Explicit user hide (Cmd-H / Dock Hide): drop temporary keep-open state (both pin and tile) so reactivating the
    // app summons it as a normal pop-up on the current workspace at its preserved pre-tiling frame
    clearTiledPopupHiddenForInvisibleWorkspace(pid: pid)
    resetMinimizedPopupWindows(pid: pid, clearTilingLayout: true)
    for window in Workspace.all.flatMap(\.allLeafWindowsRecursive) where window.app.pid == pid && window.scratchpad != nil {
        resetTemporaryKeepOpenState(window, restoreFrameNow: false)
    }
    guard let workspace = focusedWorkspace else { return nil }
    let nextFocus = updateFocusAfterDismissingPopup(
        workspace: workspace,
        dismissedPid: pid,
        wasActive: true,
        now: now,
    )
    nextFocus.windowOrNil?.nativeFocus()
    return nextFocus
}

/// Whether hiding `app` automatically (not via explicit user dismiss) should preserve the invisible-workspace restore
/// marker because `app` has a tiled pop-up window sitting on an invisible workspace
@MainActor func shouldPreserveTiledPopupAcrossAutomaticHide(of app: any AbstractApp) -> Bool {
    guard !config.scratchpads.isEmpty else { return false }
    return Workspace.all.contains { workspace in
        !workspace.isVisible && workspace.allLeafWindowsRecursive.contains {
            $0.app.pid == app.pid && $0.isPresentForPopupKeepOpen && $0.scratchpad != nil && (
                $0.parent is TilingContainer
                    || $0.isTemporarilyTiledPopupInFullscreenContainer
                    || $0.isTiledPopupHiddenForInvisibleWorkspace
            )
        }
    }
}

struct HidePopupResult {
    let didHide: Bool
    let wasActive: Bool
}

/// Hides a single pop-up app, remembering its resized frame and logging why. Distinguishes whether the hide succeeded
/// from whether the app was active when hidden.
/// Automatic hides (`isExplicitDismiss == false`) preserve the invisible-workspace restore marker whenever the app has
/// a tiled window on an invisible workspace, so every automatic hide path behaves consistently
@MainActor func hidePopupApp(_ app: MacApp, reason: String, isExplicitDismiss: Bool = false) -> HidePopupResult {
    guard !app.isAppHidden else { return HidePopupResult(didHide: false, wasActive: false) }
    let forInvisibleTiledWorkspace = !isExplicitDismiss && shouldPreserveTiledPopupAcrossAutomaticHide(of: app)
    let wasActive = app.nsApp.isActive
    guard app.hideApp() else { return HidePopupResult(didHide: false, wasActive: false) }
    if forInvisibleTiledWorkspace {
        markTiledPopupHiddenForInvisibleWorkspace(pid: app.pid)
    } else {
        clearTiledPopupHiddenForInvisibleWorkspace(pid: app.pid)
    }
    clearCachedNativeFocus(forPid: app.pid)
    clearRecentlyLaunchedScratchpadApp(app.rawAppBundleId)
    rememberScratchpadSize(appId: app.rawAppBundleId)
    eventLog("Pop-up \(app.name ?? app.rawAppBundleId ?? "?") hidden (\(reason))")
    return HidePopupResult(didHide: true, wasActive: wasActive)
}

/// Hides the pop-ups that are shown, other than `app`'s. Returns whether there were any. See: onNativeFocusChangedForScratchpads
@MainActor @discardableResult func hidePopups(otherThan app: MacApp) -> Bool {
    hidePopups(otherThan: app, reason: "focus moved to \(app.name ?? app.rawAppBundleId ?? "?")").hidAny
}

/// Hides the pop-ups that are shown, other than `app`'s (or all pop-ups if `app == nil`), skipping `excludingPids`.
/// Returns whether any were hidden and the pids of the ones that were active when hidden
@MainActor func hidePopups(
    otherThan app: MacApp?,
    excludingPids: Set<pid_t> = [],
    reason: String,
) -> (hidAny: Bool, activePids: Set<pid_t>) {
    hidePopups(otherThanPid: app?.pid, excludingPids: excludingPids, reason: reason)
}

@MainActor func hidePopups(
    otherThanPid pid: pid_t?,
    excludingPids: Set<pid_t> = [],
    reason: String,
) -> (hidAny: Bool, activePids: Set<pid_t>) {
    let keptOpenPids = keptOpenPopupPidsRightNow()
    var hidAny = false
    var activePids: Set<pid_t> = []
    for other in MacApp.allAppsMap.values
        where other.pid != pid && !excludingPids.contains(other.pid) && other.isScratchpadApp && !other.isAppHidden && !keptOpenPids.contains(other.pid)
    {
        let result = hidePopupApp(other, reason: reason)
        if result.didHide {
            hidAny = true
            if result.wasActive { activePids.insert(other.pid) }
        }
    }
    return (hidAny, activePids)
}

/// Whether activating another app should dismiss shown pop-ups (including windowless regular apps like Finder with no windows)
func shouldHidePopupsOnAppActivation(
    isRegularApp: Bool,
    isConfirmedFrontmost: Bool,
    isAwaitingExpectedFocus: Bool,
) -> Bool {
    isRegularApp && isConfirmedFrontmost && !isAwaitingExpectedFocus
}

/// Called on `NSWorkspace.didActivateApplicationNotification` so switching to a windowless regular app (e.g. Finder with
/// no windows, clicking the desktop) also dismisses shown pop-ups even though `getNativeFocusedWindow` returns `nil`
@MainActor func onAppActivatedForScratchpads(_ nsApp: NSRunningApplication) {
    let pid = nsApp.processIdentifier
    guard shouldHidePopupsOnAppActivation(
        isRegularApp: nsApp.activationPolicy == .regular,
        isConfirmedFrontmost: NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
        isAwaitingExpectedFocus: isAwaitingExpectedFocusAfterPopupHide(forActivatedPid: pid),
    ) else { return }
    let label = nsApp.localizedName ?? nsApp.bundleIdentifier ?? "pid \(pid)"
    _ = hidePopups(otherThanPid: pid, reason: "activated \(label)")
}

/// Called when macOS focus moves to `nativeFocused`, before AeroSpace adopts the focus. Implements two scratchpad rules:
/// 1. Activating a scratchpad app in any way (app hotkey, cmd-tab, Dock) brings its window to the focused workspace,
///    instead of switching to the workspace where the window happens to be
/// 2. Focusing another app hides any unhidden scratchpad apps ("click away")
@MainActor func onNativeFocusChangedForScratchpads(from prevNativeFocused: Window?, to nativeFocused: Window?) {
    if let nativeFocused, let scratchpad = nativeFocused.scratchpad {
        clearTiledPopupHiddenForInvisibleWorkspace(pid: nativeFocused.app.pid)
        if let macApp = nativeFocused.app as? MacApp, macApp.isAppHidden {
            macApp.setOptimisticHidden(false, ttl: .milliseconds(250))
        }
        if nativeFocused.parent is MacosFullscreenWindowsContainer
            || (nativeFocused.parent is MacosMinimizedWindowsContainer
                && (nativeFocused.isSticky || isTemporarilyTiledPopup(nativeFocused.windowId) || nativeFocused.app.hasPinnedPopupWindow))
            || nativeFocused.isTemporarilyTiledPopupInHiddenAppsContainer
        {
            // Preserve native container & saved return layout until normalizeLayoutReason / syncWindowsOfApp reconciles it
        } else if nativeFocused.isSticky || nativeFocused.app.hasPinnedPopupWindow {
            // Keep pinned pop-up open in place without stripping `isSticky`
            if nativeFocused.nodeWorkspace?.isVisible != true {
                bindPinnedPopupToWorkspace(nativeFocused, to: globalFocus.workspace)
            }
        } else if nativeFocused.parent is TilingContainer || nativeFocused.app.tiledPopupWindow != nil {
            // Keep temporarily tiled pop-up in its workspace tiling container
        } else {
            let workspace = globalFocus.workspace
            // Already shown here, where it stays. Unless it wasn't shown as the pop-up yet, its size was set since, it's in
            // the corner, or a sibling window of the same pop-up app is still on another workspace or in the corner
            let siblingsInPlace = siblingScratchpadWindows(of: nativeFocused).allSatisfy {
                $0.isFloating && $0.nodeWorkspace == workspace &&
                    ($0 as? MacWindow)?.isHiddenInCorner != true &&
                    !hasPreTilingPopupFrame($0.windowId)
            }
            let isInPlace = nativeFocused.isFloating && nativeFocused.nodeWorkspace == workspace &&
                (nativeFocused as? MacWindow)?.isHiddenInCorner != true &&
                siblingsInPlace &&
                !hasPreTilingPopupFrame(nativeFocused.windowId) &&
                popupFrameToShow(nativeFocused, nativeFocused.namedScratchpad?.name, scratchpad, asked: .kept) == .kept
            if !isInPlace {
                summonScratchpadWindow(nativeFocused, scratchpad, to: workspace)
            }
        }
    }
    if let nativeFocused, let focusedApp = nativeFocused.app as? MacApp {
        hidePopups(otherThan: focusedApp)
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
/// user resized it: that size is remembered. See: rememberScratchpadSize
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
          (window as? MacWindow)?.isHiddenInCorner != true, !window.app.isAppHidden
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
          let size = await size(window), size != gesture.startSize
    else { return } // E.g. the window was moved by its title bar, or clicked
    // Only the sides that the user dragged. The other one can be at the app's minimum size, which isn't a choice
    onWindowResizedByUser(window, to: size, width: size.width != gesture.startSize.width, height: size.height != gesture.startSize.height)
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
    // The pop-up is at that size already
    for (windowId, last) in popupConfigSizes where last.name == name {
        popupConfigSizes[windowId] = (name, last.appId, resized.widthPercent, resized.heightPercent)
    }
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
