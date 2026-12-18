import AppKit
import Common

// MARK: - Temporary in-memory keep-open state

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
    window.placePopupOnVisibleWorkspace(restored)
    return true
}

@MainActor func prunePopupKeepOpenState() {
    preTilingPopupFrames = preTilingPopupFrames.filter { windowId, _ in
        Window.get(byId: windowId)?.scratchpad != nil
    }
    temporarilyTiledPopupWindowIds = temporarilyTiledPopupWindowIds.filter { windowId in
        Window.get(byId: windowId)?.scratchpad != nil
    }
}

// MARK: - Predicates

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
    case keptLive(isAutoDetectedOnly: Bool)
    case pinned
    case tiled
}

/// If `app` is currently kept open (kept live, pinned, or tiled — even via an `.invisible` window on another Space) AND
/// is effectively focused, returns its keep-open kind so the scratchpad shortcut shows the status HUD instead of hiding
@MainActor func focusedKeptOpenPopupKind(
    of app: any AbstractApp,
    in focus: LiveFocus = globalFocus,
    frontmostPid: pid_t? = nil,
) -> KeptOpenPopupKind? {
    guard isPopupAppEffectivelyFocused(pid: app.pid, app: app, in: focus, frontmostPid: frontmostPid) else { return nil }
    if let focused = focus.windowOrNil, focused.app.pid == app.pid, focused.isKeptLive {
        return .keptLive(isAutoDetectedOnly: focused.isAutoDetectedShared && !focused.isManuallyKeptLive)
    }
    if app.hasKeptLivePopupWindow {
        let keptLiveWindows = Workspace.all.flatMap(\.allLeafWindowsRecursive).filter {
            $0.app.pid == app.pid && $0.scratchpad != nil && $0.isKeptLive
        }
        let isAutoOnly = !keptLiveWindows.isEmpty && keptLiveWindows.allSatisfy { $0.isAutoDetectedShared && !$0.isManuallyKeptLive }
        return .keptLive(isAutoDetectedOnly: isAutoOnly)
    }
    if app.hasPinnedPopupWindow { return .pinned }
    if app.isPopupKeptOpenOnAnyWorkspace { return .tiled }
    return nil
}

/// Whether pressing the pop-up shortcut should dismiss (hide) `app` rather than show/focus it:
/// only when `app` is NOT temporarily kept open anywhere AND is effectively focused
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

/// PIDs of pop-up apps currently kept open (kept live anywhere, pinned anywhere, or tiled on a visible workspace),
/// computed in one O(W) pass
@MainActor func keptOpenPopupPidsRightNow() -> Set<pid_t> {
    guard !config.scratchpads.isEmpty else { return [] }
    var pids: Set<pid_t> = []
    for workspace in Workspace.all {
        let isVisible = workspace.isVisible
        for window in workspace.allLeafWindowsRecursive
            where window.scratchpad != nil && window.isPresentForPopupKeepOpen && !window.app.isAppHidden
        {
            if window.isSticky || window.isKeptLive || (isVisible && window.isTiledPopup) {
                pids.insert(window.app.pid)
            }
        }
    }
    return pids
}

/// Whether hiding `app` automatically (not via explicit user dismiss) should preserve the invisible-workspace restore
/// marker because `app` has a tiled pop-up window sitting on an invisible workspace
@MainActor func shouldPreserveTiledPopupAcrossAutomaticHide(of app: any AbstractApp) -> Bool {
    guard !config.scratchpads.isEmpty else { return false }
    return Workspace.all.contains { workspace in
        !workspace.isVisible && workspace.allLeafWindowsRecursive.contains {
            $0.app.pid == app.pid && $0.isPresentForPopupKeepOpen && ($0.isTiledPopup || $0.isTiledPopupHiddenForInvisibleWorkspace)
        }
    }
}

/// Selects the active kept-open window candidate (preferring kept-live over pinned over tiled, and `lastFocusedId`)
@MainActor func selectKeptOpenPopupWindow(from windows: [Window], lastFocusedId: OpaqueWindowId? = nil) -> Window? {
    let keptLive = windows.filter(\.isKeptLivePopupCandidate)
    if let match = keptLive.first(where: { $0.windowId == lastFocusedId }) ?? keptLive.first {
        return match
    }
    let pinned = windows.filter(\.isPinnedPopupCandidate)
    if let match = pinned.first(where: { $0.windowId == lastFocusedId }) ?? pinned.first {
        return match
    }
    let tiled = windows.filter(\.isTiledPopupCandidate)
    return tiled.first(where: { $0.windowId == lastFocusedId }) ?? tiled.first
}

extension AbstractApp {
    var displayName: String {
        if let name, !name.isEmpty { return name }
        return rawAppBundleId ?? "Window"
    }

    /// Whether any present window of this pop-up app (optionally excluding `excluded`) is currently pinned (`isSticky`)
    @MainActor func hasPinnedPopupWindow(excluding excluded: Window? = nil) -> Bool {
        guard !config.scratchpads.isEmpty, !isAppHidden else { return false }
        return Workspace.all.flatMap(\.allLeafWindowsRecursive).contains {
            $0 !== excluded && $0.app.pid == pid && $0.isPresentForPopupKeepOpen && $0.scratchpad != nil && $0.isSticky
        }
    }

    @MainActor var hasPinnedPopupWindow: Bool { hasPinnedPopupWindow(excluding: nil) }

    /// Present active tiled window of this pop-up app (optionally excluding `excluded`), if any
    @MainActor func tiledPopupWindow(excluding excluded: Window? = nil) -> Window? {
        guard !config.scratchpads.isEmpty else { return nil }
        return Workspace.all.flatMap(\.allLeafWindowsRecursive).first {
            $0 !== excluded && $0.app.pid == pid && $0.isPresentForPopupKeepOpen && $0.isActiveTiledPopup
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

    /// Whether this pop-up app has any kept-open window (kept live, pinned, or tiled on any workspace — visible or invisible)
    @MainActor var isPopupKeptOpenOnAnyWorkspace: Bool {
        guard !config.scratchpads.isEmpty else { return false }
        return Workspace.all.flatMap(\.allLeafWindowsRecursive).contains {
            $0.app.pid == pid && $0.isPresentForPopupKeepOpen && $0.isKeptOpenPopup
        }
    }

    /// Whether this pop-up app has any temporarily pinned or tiled window (excluding Keep Live-only windows)
    @MainActor var hasPinnedOrTiledPopupOnAnyWorkspace: Bool {
        guard !config.scratchpads.isEmpty else { return false }
        return Workspace.all.flatMap(\.allLeafWindowsRecursive).contains {
            $0.app.pid == pid && $0.isPresentForPopupKeepOpen && $0.isPinnedOrTiledPopup
        }
    }
}

extension MacApp {
    @MainActor var keptOpenPopupWindowCandidate: MacWindow? {
        selectKeptOpenPopupWindow(
            from: MacWindow.allWindows.filter { $0.macApp === self },
            lastFocusedId: lastFocusedNativeWindowOpaqueId,
        ) as? MacWindow
    }
}

extension Window {
    /// Whether `self` is a pop-up window in a tiled state (in a tiling container, or intentionally tiled before
    /// entering macOS native fullscreen)
    @MainActor var isTiledPopup: Bool {
        guard scratchpad != nil else { return false }
        return parent is TilingContainer
            || (parent is MacosFullscreenWindowsContainer && isTemporarilyTiledPopup(windowId))
    }

    /// Whether `self` is an intentionally tiled pop-up parked in `MacosHiddenAppsWindowsContainer`
    @MainActor var isParkedTiledPopup: Bool {
        scratchpad != nil && parent is MacosHiddenAppsWindowsContainer && isTemporarilyTiledPopup(windowId)
    }

    /// Whether `self` is a tiled pop-up currently hidden only because its workspace is invisible
    /// (works under both `automatically-unhide-macos-hidden-apps = true` and `false`, including native fullscreen)
    @MainActor var isTiledPopupHiddenForInvisibleWorkspace: Bool {
        guard scratchpad != nil, app.isAppHidden,
              tiledPopupAppsHiddenForInvisibleWorkspace.contains(app.pid)
        else { return false }
        if isTiledPopup { return true }
        if parent is MacosHiddenAppsWindowsContainer, case .macos(prevParentKind: .tilingContainer) = layoutReason {
            return true
        }
        return false
    }

    /// Whether `self` is currently an active tiled pop-up (visible desktop/fullscreen tile, parked mid-reactivation,
    /// or auto-hidden for its invisible workspace)
    @MainActor var isActiveTiledPopup: Bool {
        ((isTiledPopup || isParkedTiledPopup) && !app.isAppHidden)
            || isTiledPopupHiddenForInvisibleWorkspace
    }

    /// Whether `self` is a focusable kept-live pop-up candidate for shortcut / focus-app keep-open handling
    @MainActor var isKeptLivePopupCandidate: Bool {
        lifeStatus == .alive && scratchpad != nil && !app.isAppHidden && isKeptLive &&
            !(parent is MacosPopupWindowsContainer) && !(parent is MacosMinimizedWindowsContainer)
    }

    /// Whether `self` is a focusable pinned pop-up candidate for shortcut / focus-app keep-open handling
    @MainActor var isPinnedPopupCandidate: Bool {
        lifeStatus == .alive && scratchpad != nil && !app.isAppHidden && isSticky &&
            !(parent is MacosPopupWindowsContainer) && !(parent is MacosMinimizedWindowsContainer)
    }

    /// Whether `self` is a focusable tiled pop-up candidate for shortcut / focus-app keep-open handling
    @MainActor var isTiledPopupCandidate: Bool {
        lifeStatus == .alive && isActiveTiledPopup
    }

    /// Whether `self` is temporarily pinned or tiled as a pop-up (shown under the menu bar "Kept Open" section)
    @MainActor var isPinnedOrTiledPopup: Bool {
        (scratchpad != nil && !app.isAppHidden && isSticky) || isActiveTiledPopup
    }

    /// Whether `self` is temporarily kept open (kept live, pinned across workspaces, or actively tiled)
    @MainActor var isKeptOpenPopup: Bool {
        (scratchpad != nil && !app.isAppHidden && (isSticky || isKeptLive)) || isActiveTiledPopup
    }

    /// Whether `self` counts as present for pop-up keep-open tracking (alive, or a non-dead kept-open window —
    /// kept live, pinned, intentionally tiled, or native-fullscreen — currently `.invisible` on another macOS Space)
    @MainActor var isPresentForPopupKeepOpen: Bool {
        lifeStatus == .alive || (
            lifeStatus == .invisible && (
                isSticky
                    || isKeptLive
                    || isTemporarilyTiledPopup(windowId)
                    || parent is MacosFullscreenWindowsContainer
            )
        )
    }

    /// Whether `self` must NOT be auto-hidden right now when focus moves to another app
    @MainActor var isKeptOpenPopupRightNow: Bool {
        guard scratchpad != nil, isPresentForPopupKeepOpen, !app.isAppHidden else { return false }
        return isSticky || isKeptLive || (isTiledPopup && nodeWorkspace?.isVisible == true)
    }
}

// MARK: - Window & app keep-open transitions

/// All non-dead pop-up windows of `pid` across every workspace and the minimized container
@MainActor func allNonDeadPopupWindows(pid: pid_t, excluding excluded: Window? = nil) -> [Window] {
    let workspaceWindows = Workspace.all.flatMap(\.allLeafWindowsRecursive)
    let minimizedWindows = macosMinimizedWindowsContainer.children.filterIsInstance(of: Window.self)
    return (workspaceWindows + minimizedWindows).filter {
        $0 !== excluded && $0.app.pid == pid && $0.lifeStatus != .dead && $0.scratchpad != nil
    }
}

/// Unhides a pop-up app in place (without summoning/floating its windows) and syncs any windows parked in
/// `MacosHiddenAppsWindowsContainer` when `automatically-unhide-macos-hidden-apps = false`
@MainActor func unhidePopupAppInPlace(_ app: any AbstractApp, syncHiddenContainer: Bool = true) async -> Bool {
    clearTiledPopupHiddenForInvisibleWorkspace(pid: app.pid)
    if app.isAppHidden {
        guard app.unhideApp() else { return false }
    }
    if syncHiddenContainer && !config.automaticallyUnhideMacosHiddenApps {
        try? await syncWindowsOfApp(pid: app.pid, isHidden: false)
    }
    return true
}

/// Floats a tiled pop-up window onto `workspace`, optionally restoring its saved pre-tiling frame immediately
@MainActor func floatTiledPopupAndRestoreFrame(_ window: Window, on workspace: Workspace, restoreFrameNow: Bool = true) {
    window.isFullscreen = false
    window.bindAsFloatingWindow(to: workspace)
    if restoreFrameNow {
        if !restorePreTilingPopupFrame(window, in: workspace), let size = window.lastFloatingSize {
            window.setAxFrame(nil, size)
        }
    }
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

/// Reconciles every non-dead sibling of `window` when `window` is pinned open on `workspace`
@MainActor func syncPopupSiblingsForPin(of window: Window, on workspace: Workspace) {
    for sibling in allNonDeadPopupWindows(pid: window.app.pid, excluding: window) {
        if sibling.isKeptLive { continue }
        clearTemporarilyTiledPopup(sibling.windowId)
        switch sibling.parent {
            case is MacosPopupWindowsContainer:
                continue
            case is MacosMinimizedWindowsContainer:
                sibling.isSticky = false
                normalizeUnconventionalPopupReturnLayout(sibling)
            case is MacosFullscreenWindowsContainer, is MacosHiddenAppsWindowsContainer:
                normalizeUnconventionalPopupReturnLayout(sibling)
            case is TilingContainer:
                if sibling.lifeStatus == .alive {
                    floatTiledPopupAndRestoreFrame(sibling, on: workspace)
                } else if let siblingWs = sibling.nodeWorkspace {
                    sibling.isFullscreen = false
                    sibling.bindAsFloatingWindow(to: siblingWs)
                }
                sibling.isSticky = true
            default: // FloatingWindowsContainer
                if sibling.lifeStatus == .alive && sibling.nodeWorkspace != workspace {
                    sibling.bindAsFloatingWindow(to: workspace)
                }
                sibling.isSticky = true
        }
    }
}

/// Clears `isSticky` on every non-dead pop-up window of `pid` (including minimized, native-fullscreen, and `.invisible`
/// windows on other macOS Spaces) without moving, unminimizing, or disturbing them
@MainActor func clearStickyOnAllPopupWindows(pid: pid_t, excluding excluded: Window? = nil) {
    for window in allNonDeadPopupWindows(pid: pid, excluding: excluded) {
        window.isSticky = false
    }
}

/// Moves a pinned pop-up window (and any non-minimized, non-fullscreen siblings of the same app) to `workspace`
/// while preserving `isSticky = true`
@MainActor func bindPinnedPopupToWorkspace(_ window: Window, to workspace: Workspace) {
    for candidate in siblingScratchpadWindows(of: window) + [window] {
        if candidate.nodeWorkspace != workspace || !candidate.isFloating {
            candidate.layoutReason = .standard
            candidate.prevTilingSlot = nil
            candidate.bindAsFloatingWindow(to: workspace)
        }
        candidate.isSticky = true
    }
}

/// Drops temporary pin/tile state from `window`. When `restoreFrameNow` is true (window stays visible on screen),
/// applies its saved pre-tiling frame immediately; otherwise preserves `preTilingPopupFrames` for the next summon
@MainActor func resetTemporaryKeepOpenState(_ window: Window, restoreFrameNow: Bool) {
    clearTemporarilyTiledPopup(window.windowId)
    window.isSticky = false
    if window.parent is TilingContainer, let workspace = window.nodeWorkspace {
        let prevMru = workspace.mostRecentWindowInMruOrder
        floatTiledPopupAndRestoreFrame(window, on: workspace, restoreFrameNow: restoreFrameNow)
        if let prevMru, prevMru !== window, prevMru.nodeWorkspace == workspace {
            prevMru.markAsMostRecentChild()
        }
    } else if window.parent is MacosHiddenAppsWindowsContainer
        || window.parent is MacosFullscreenWindowsContainer
        || window.parent is MacosMinimizedWindowsContainer
    {
        normalizeUnconventionalPopupReturnLayout(window)
    }
}

/// Whether `focus-app` / `scratchpad` should focus `window` in place instead of summoning it as a floating pop-up
@MainActor func shouldFocusPopupWindowInPlace(_ window: Window) -> Bool {
    window.isKeptOpenPopup
        || window.app.isPopupKeptOpenOnAnyWorkspace
        || window.parent is MacosFullscreenWindowsContainer
        || window.isParkedTiledPopup
        || (window.parent is MacosMinimizedWindowsContainer && (window.isSticky || isTemporarilyTiledPopup(window.windowId)))
}

/// Focuses a kept-open, natively fullscreen, parked-tiled, or minimized kept-open pop-up window in place without
/// summoning/floating it. Returns `false` if unhiding fails
@MainActor func focusPopupWindowInPlace(
    _ window: Window,
    nsApp: NSRunningApplication? = nil,
    hideOtherPopups: Bool = false,
) async -> Bool {
    let app = window.app
    guard await unhidePopupAppInPlace(app) else { return false }
    if window.parent is MacosMinimizedWindowsContainer {
        window.setNativeMinimized(false)
        if hideOtherPopups, let macApp = app as? MacApp {
            hideOtherPopupsAndSuppressFallback(for: window, otherThan: macApp)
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
        hideOtherPopupsAndSuppressFallback(for: window, otherThan: macApp)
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
    clearKeepLiveState(forClosedWindowId: windowId)
    clearTemporarilyTiledPopup(windowId)
    _ = preTilingPopupFrames.removeValue(forKey: windowId)
    guard wasKeptOpenPopup else { return }
    hideRemainingPopupSiblingsIfInactive(app: app, reason: "last kept-open window closed")
}

/// Hides a pop-up app right away if it is no longer kept open on a visible workspace and is not effectively focused.
/// Set `isExplicitDismiss: true` only when the user explicitly ended ALL keep-open state for the app; otherwise
/// preserves the invisible-workspace restore marker if another tile still lives on an invisible workspace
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
    let windows = allNonDeadPopupWindows(pid: pid)
    guard !windows.isEmpty else { return }
    let app = windows[0].app
    let hasWorkspaceWindow = windows.contains { !($0.parent is MacosMinimizedWindowsContainer) }
    let staysVisible = hasWorkspaceWindow && isPopupAppEffectivelyFocused(pid: pid, app: app, frontmostPid: frontmostPid)
    for window in windows {
        resetTemporaryKeepOpenState(window, restoreFrameNow: staysVisible && window.lifeStatus == .alive)
    }
    guard hasWorkspaceWindow else { return }
    eventLog("Pop-up \(app.displayName) returned to pop-up mode")
    if !staysVisible {
        hidePopupAppIfInactive(app, reason: "returned to pop-up", isExplicitDismiss: true, frontmostPid: frontmostPid)
    } else if !app.isPopupKeptOpenOnAnyWorkspace {
        showReturnedToPopupHud(appName: app.displayName, on: globalFocus.workspace.workspaceMonitorInfo)
    }
}

/// Resizes `window` to match updated pop-up config `pad` from Window Panel without cancelling temporary keep-open state
/// or disturbing sibling windows:
/// - Tiled pop-ups keep their tile intact and update their saved pre-tiling frame for when they float back
/// - Floating pop-ups (normal, pinned, or floating sibling of a tiled window) resize in place without moving siblings
@MainActor func resizeScratchpadWindowInPlace(_ window: Window, to pad: Scratchpad, in workspace: Workspace) {
    let area = workspace.workspaceMonitorInfo.visibleRect
    let configured = scratchpadFrame(pad, monitorVisibleRect: area)
    if window.isTiledPopup {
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
    window.placePopupOnVisibleWorkspace(rect)
}

extension Window {
    @MainActor func placePopupOnVisibleWorkspace(_ rect: Rect) {
        if let macWindow = self as? MacWindow {
            macWindow.placeOnVisibleWorkspace(rect)
        } else {
            setAxFrame(rect.topLeftCorner, rect.size)
        }
    }
}

@MainActor func showReturnedToPopupHud(appName: String, on monitor: MonitorInfo?) {
    PopupStatusHud.shared.show(
        symbol: "rectangle.center.inset.filled",
        title: "\(appName) back to pop-up",
        subtitle: "Auto-hides when you switch away",
        on: monitor,
    )
}
