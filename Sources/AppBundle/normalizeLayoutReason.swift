import AppKit
import Common

/// Whether `normalizeLayoutReason` can skip asking the app via AX for this window's native fullscreen/minimized state
/// because it's a hidden pop-up whose app is currently hidden by macOS
@MainActor func canSkipNativeStateQueryInNormalizeLayoutReason(_ window: Window) -> Bool {
    guard window.isHiddenPopup, window.app.isAppHidden else { return false }
    return switch window.windowParentCases {
        case .floatingWindowsContainer, .tilingContainer, .macosHiddenAppsWindowsContainer: true
        case .macosFullscreenWindowsContainer, .macosMinimizedWindowsContainer, .macosPopupWindowsContainer, nil: false
    }
}

@MainActor func normalizeLayoutReason() async throws {
    // All the apps are asked at once, rather than one workspace and one app after another
    let cm = CancellationMode.cancellable
    let workspaces = Workspace.all.map { (workspace: $0, windows: $0.allLeafWindowsRecursive) }
    let minimized = macosMinimizedWindowsContainer.children.filterIsInstance(of: Window.self)
    let allWindows = workspaces.flatMap(\.windows) + minimized
    var windowStates: [OpaqueWindowId: MacosWindowNativeState] = [:]
    var windowsToQuery: [Window] = []
    for window in allWindows {
        if canSkipNativeStateQueryInNormalizeLayoutReason(window) {
            windowStates[window.windowId] = .normal
        } else if let macApp = window.app as? MacApp, macApp.shouldSkipBackgroundAxProbe() {
            // The app's AX thread timed out or is still blocked on an earlier probe; keep its current layout reason
            continue
        } else {
            windowsToQuery.append(window)
        }
    }
    let states = try await windowsToQuery.mapConcurrentlyOnMain(cm) { try await $0.getMacosWindowNativeState(cm) }
    for (window, state) in zip(windowsToQuery, states) {
        if let state { windowStates[window.windowId] = state }
    }
    var hiddenApps: [pid_t: Bool] = [:]
    if !config.automaticallyUnhideMacosHiddenApps {
        let macApps = Array(Set(allWindows.compactMap { $0.app as? MacApp }))
        var appsToQuery: [MacApp] = []
        for app in macApps {
            if (app.isScratchpadApp && app.isAppHidden) || app.shouldSkipBackgroundAxProbe() {
                hiddenApps[app.pid] = app.isAppHidden
            } else {
                appsToQuery.append(app)
            }
        }
        let isHidden = try await appsToQuery.mapConcurrentlyOnMain(cm) { try await $0.isHidden(cm) }
        for (app, hidden) in zip(appsToQuery, isHidden) {
            hiddenApps[app.pid] = hidden
        }
        for window in allWindows where !(window.app is MacApp) {
            hiddenApps[window.app.pid] = window.app.isAppHidden
        }
    }
    for (workspace, windows) in workspaces {
        try await _normalizeLayoutReason(workspace: workspace, windows: windows, windowStates, hiddenApps)
    }
    for window in minimized {
        guard let state = windowStates[window.windowId] else { continue }
        // Only once it comes back: a workspace that was removed is created again for it
        let workspace = state == .nativeMinimized ? globalFocus.workspace : workspaceAfterMinimized(window)
        if state != .nativeMinimized {
            eventLog("\(window.logDescription) is no longer minimized, back to workspace \(workspace.name)")
        }
        try await _normalizeLayoutReason(workspace: workspace, windows: [window], windowStates, hiddenApps)
        // Brought back by the user, e.g. from the Dock: macOS focused it while it was minimized, which AeroSpace couldn't
        // follow then. See: updateFocusCache
        if !(window.parent is MacosMinimizedWindowsContainer) && isKnownNativeFocused(window) {
            _ = window.focusWindow()
        }
    }
    try await validateStillPopups()
}

/// A minimized window comes back to the workspace it was on, also if the workspace was removed meanwhile for being empty.
/// Focusing it, e.g. from the Dock, goes there. A pinned window follows its monitor: it comes back to the workspace that
/// the monitor shows. A pop-up window whose sibling was moved to another workspace rejoins its tiled sibling's workspace
@MainActor func workspaceAfterMinimized(_ window: Window) -> Workspace {
    if window.scratchpad != nil,
       let tiledWorkspace = window.app.tiledPopupWindow(excluding: window)?.nodeWorkspace
    {
        return tiledWorkspace
    }
    guard let name = window.workspaceBeforeMinimized else { return globalFocus.workspace }
    let workspace = Workspace.get(byName: name)
    return window.isSticky ? workspace.workspaceMonitorInfo.visibleWorkspace : workspace
}

@MainActor private func validateStillPopups() async throws {
    for node in macosPopupWindowsContainer.children {
        let popup = (node as! MacWindow)
        if popup.macApp.shouldSkipBackgroundAxProbe() { continue }
        let windowLevel = try await popup.getWindowLevel(.cancellable)
        if try await popup.isWindowHeuristic(windowLevel, .cancellable) {
            try await popup.relayoutWindow(on: globalFocus.workspace, .cancellable)
            await runOnWindowDetected(ifConventional: popup)
        }
    }
}

@MainActor func _normalizeLayoutReason(
    workspace: Workspace,
    windows: [Window],
    _ windowStates: [OpaqueWindowId: MacosWindowNativeState],
    _ hiddenApps: [pid_t: Bool],
) async throws {
    for window in windows {
        guard let state = windowStates[window.windowId] else { continue }
        let isMacosFullscreen = state == .nativeFullscreen
        let isMacosMinimized = state == .nativeMinimized
        if !isMacosMinimized, let macWindow = window as? MacWindow, macWindow.borderVisibility == .minimized {
            macWindow.borderVisibility = .unverified
        }
        let isMacosWindowOfHiddenApp = !isMacosFullscreen && !isMacosMinimized && hiddenApps[window.app.pid] == true
        switch window.layoutReason {
            case .standard:
                guard window.windowParentCases != nil else { continue }
                switch true {
                    case isMacosFullscreen:
                        enterMacOsNativeUnconventionalState(window: window, container: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER)
                    case isMacosMinimized:
                        enterMacOsNativeUnconventionalState(window: window, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
                    case isMacosWindowOfHiddenApp:
                        enterMacOsNativeUnconventionalState(window: window, container: workspace.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER)
                    default:
                        if window.scratchpad != nil && window.isFloating && workspace.isVisible && !window.app.isAppHidden && hasPreTilingPopupFrame(window.windowId) {
                            window.isFullscreen = false
                            _ = restorePreTilingPopupFrame(window, in: workspace)
                        }
                }
            case .macos(let prevParentKind):
                if !isMacosFullscreen && !isMacosMinimized && !isMacosWindowOfHiddenApp {
                    let wasHiddenAppContainer = window.parent is MacosHiddenAppsWindowsContainer
                    try await exitMacOsNativeUnconventionalState(window: window, prevParentKind: prevParentKind, workspace: workspace, .cancellable)
                    if wasHiddenAppContainer && !(window.parent is MacosHiddenAppsWindowsContainer) && isKnownNativeFocused(window) {
                        _ = window.focusWindow()
                    }
                }
        }
    }
}

/// Hidden app windows leave their slot as soon as macOS says the app is hidden, and come back as soon as it's shown.
/// Otherwise the layout that runs right away would still treat them the old way: park a hidden window in the corner,
/// or give its space to its neighbors while it's shown
@MainActor func syncWindowsOfApp(pid: pid_t, isHidden: Bool) async throws {
    if config.automaticallyUnhideMacosHiddenApps { return }
    for workspace in Workspace.all {
        let windows = workspace.allLeafWindowsRecursive.filter { $0.app.pid == pid }
        // The last one to leave comes back first, so that each one finds its place as it left it
        for window in isHidden ? windows : windows.reversed() {
            switch window.layoutReason {
                case .standard where isHidden:
                    guard let parent = window.windowParentCases else { continue }
                    switch parent.kind {
                        case .tilingContainer, .floatingWindowsContainer:
                            enterMacOsNativeUnconventionalState(window: window, container: workspace.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER)
                        default: break
                    }
                case .macos(let prevParentKind) where !isHidden && window.parent is MacosHiddenAppsWindowsContainer:
                    try await exitMacOsNativeUnconventionalState(window: window, prevParentKind: prevParentKind, workspace: workspace, .cancellable)
                    if !(window.parent is MacosHiddenAppsWindowsContainer) && isKnownNativeFocused(window) {
                        _ = window.focusWindow()
                    }
                default: break
            }
        }
    }
}

/// Moves the window out of its conventional parent into one of the macOS native state containers (hidden app,
/// minimized, native fullscreen), remembering where it was so that ``exitMacOsNativeUnconventionalState`` can put it back
@MainActor func enterMacOsNativeUnconventionalState(window: Window, container: NonLeafTreeNodeObject, adaptiveWeight: CGFloat) {
    guard let parent = window.windowParentCases else { return }
    (window as? MacWindow)?.invalidateVisibility(container === macosMinimizedWindowsContainer ? .minimized : .unverified)
    let workspaceBefore = window.nodeWorkspace
    let prevMru = container is MacosHiddenAppsWindowsContainer ? workspaceBefore?.mostRecentWindowInMruOrder : nil
    let wasKeptOpenPopup = container === macosMinimizedWindowsContainer && window.isKeptOpenPopup
    if container === macosMinimizedWindowsContainer, let workspace = workspaceBefore {
        window.workspaceBeforeMinimized = workspace.name
    }
    switch parent.kind {
        case .tilingContainer, .floatingWindowsContainer, .macosPopupWindowsContainer:
            window.layoutReason = .macos(prevParentKind: parent.kind)
            window.prevTilingSlot = PrevTilingSlot(window)
        case .macosMinimizedWindowsContainer, .macosHiddenAppsWindowsContainer, .macosFullscreenWindowsContainer:
            // Already in an unconventional state (e.g. a hidden app's window got minimized). Keep the original reason
            if case .standard = window.layoutReason {
                window.layoutReason = .macos(prevParentKind: parent.kind)
            }
    }
    window.bind(to: container, adaptiveWeight: adaptiveWeight, index: INDEX_BIND_LAST)
    // Hiding a window into the hidden-apps container must not promote it above the workspace's actually focused window
    if let prevMru, prevMru !== window, prevMru.nodeWorkspace == workspaceBefore {
        prevMru.markAsMostRecentChild()
    }
    if wasKeptOpenPopup {
        hideRemainingPopupSiblingsIfInactive(app: window.app, reason: "last kept-open window minimized")
    }
}

@MainActor func exitMacOsNativeUnconventionalState(
    window: Window,
    prevParentKind: WindowParentCases.Kind,
    workspace: Workspace,
    _ cm: CancellationMode,
    restorePopupFrameNow: Bool = true,
) async throws {
    let wasHiddenAppContainer = window.parent is MacosHiddenAppsWindowsContainer
    let prevMru = wasHiddenAppContainer ? workspace.mostRecentWindowInMruOrder : nil
    window.layoutReason = .standard
    window.workspaceBeforeMinimized = nil
    let prevTilingSlot = window.prevTilingSlot
    window.prevTilingSlot = nil
    switch prevParentKind {
        case .floatingWindowsContainer:
            window.bindAsFloatingWindow(to: workspace)
        case .tilingContainer:
            if let prevTilingSlot, window.bindToPrevTilingSlot(prevTilingSlot, workspace: workspace) {
                break
            }
            try await window.relayoutWindow(on: workspace, cm, forceTile: true)
        case .macosPopupWindowsContainer: // Since the window was minimized/fullscreened it was mistakenly detected as popup. Relayout the window
            if window.scratchpad != nil && !isTemporarilyTiledPopup(window.windowId) {
                window.bindAsFloatingWindow(to: workspace)
            } else {
                try await window.relayoutWindow(on: workspace, cm)
            }
        // The window was moved by macos-native-fullscreen/macos-native-minimize commands, which only record prevTilingSlot
        case .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer, .macosHiddenAppsWindowsContainer:
            if window.scratchpad != nil && !isTemporarilyTiledPopup(window.windowId) {
                window.bindAsFloatingWindow(to: workspace)
                break
            }
            if let prevTilingSlot, window.bindToPrevTilingSlot(prevTilingSlot, workspace: workspace) {
                break
            }
            try await window.relayoutWindow(on: workspace, cm)
    }
    if window.scratchpad != nil && window.isFloating {
        window.isFullscreen = false
        if restorePopupFrameNow && workspace.isVisible && !window.app.isAppHidden {
            _ = restorePreTilingPopupFrame(window, in: workspace)
        }
    }
    if let prevMru, prevMru !== window, prevMru.nodeWorkspace == workspace {
        prevMru.markAsMostRecentChild()
    }
}

extension Window {
    /// Returns false if the slot can't be restored (e.g. its container and neighbor are gone, or moved to another workspace)
    @MainActor
    func bindToPrevTilingSlot(_ slot: PrevTilingSlot, workspace: Workspace) -> Bool {
        // 1. The original container is still there and still has the same shape
        if let parent = slot.parent, parent.nodeWorkspace == workspace, parent.lifeStatus != .deadOrInvisible,
           parent.orientation == slot.orientation, parent.layout == slot.layout
        {
            bindTakingShare(of: parent.inhabitedChildren, share: slot.share, parent: parent, index: min(slot.index, parent.children.count))
            return true
        }
        // 2. The original container got flattened when this window left it. Recreate the split around the neighbor
        guard let neighbor = slot.neighbor, neighbor !== self, neighbor.nodeWorkspace == workspace,
              let neighborParent = neighbor.parent as? TilingContainer,
              let neighborIndex = neighbor.ownIndex(in: .all) else { return false }
        if neighborParent.orientation == slot.orientation && neighborParent.layout == slot.layout {
            // The space comes from the neighbor only, the way it was split
            bindTakingShare(of: [neighbor], share: slot.shareWithNeighbor, parent: neighborParent, index: slot.isAfterNeighbor ? neighborIndex + 1 : neighborIndex)
        } else {
            let neighborBinding = neighbor.unbindFromParent()
            let container = TilingContainer(
                parent: neighborParent,
                adaptiveWeight: neighborBinding.adaptiveWeight,
                slot.orientation,
                slot.layout,
                index: neighborBinding.index,
            )
            // The neighbor took all the space of the new container. Split it the way it was
            let size = neighbor.lastAppliedLayoutVirtualRect?.getDimension(slot.orientation) ?? (slot.weight + slot.neighborWeight)
            neighbor.bind(to: container, adaptiveWeight: size * (1 - slot.shareWithNeighbor), index: 0)
            bind(to: container, adaptiveWeight: size * slot.shareWithNeighbor, index: slot.isAfterNeighbor ? INDEX_BIND_LAST : 0)
        }
        return true
    }

    /// Binds the window with the given part of the space of `siblings`, which give it up in proportion to their size.
    /// The total weight stays the same, so the layout keeps that split
    @MainActor
    private func bindTakingShare(of siblings: [TreeNode], share: CGFloat, parent: TilingContainer, index: Int) {
        let orientation = parent.orientation
        let total = CGFloat(siblings.sumOfDouble { $0.getWeight(orientation) })
        guard parent.layout == .tiles, total > 0, share < 1 else {
            bind(to: parent, adaptiveWeight: WEIGHT_AUTO, index: index) // An even split
            return
        }
        let share = share.coerce(in: 0.05 ... 0.95)
        for sibling in siblings {
            sibling.setWeight(orientation, sibling.getWeight(orientation) * (1 - share))
        }
        bind(to: parent, adaptiveWeight: total * share, index: index)
    }
}
