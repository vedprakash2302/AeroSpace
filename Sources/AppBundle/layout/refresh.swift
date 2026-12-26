import AppKit
import Common

@MainActor
private var activeRefreshTask: Task<(), any Error>? = nil
@MainActor
private var heavyRefreshGate = HeavyRefreshGate()

/// A layout that runs right away, before the refresh finds new windows and the like, so that the windows move sooner
enum OptimisticPreLayout: Equatable {
    case no
    case yes
    /// Only if the focused workspace has a window of the app once the focus is updated. An app is activated before its
    /// focused window is known sometimes. The layout would hide its windows in the corner then, only to show them again
    case ifFocusedWorkspaceHasWindowOf(pid_t)

    /// The pre-layout of two refreshes that run as one. A refresh that doesn't ask for one doesn't take it from the other,
    /// and the app activated last is the one that counts
    func merged(withNewer newer: OptimisticPreLayout) -> OptimisticPreLayout {
        switch (self, newer) {
            case (_, .no), (.yes, _): self
            case (_, .yes), (_, .ifFocusedWorkspaceHasWindowOf): newer
        }
    }
}

struct HeavyRefresh {
    let event: RefreshSessionEvent
    let optimisticPreLayout: OptimisticPreLayout
}

/// A heavy refresh that is asked for while a light session runs waits until it ends. Otherwise, it runs alongside it,
/// e.g. before the session focuses the window that it switched to. The refreshes asked for meanwhile run as one
struct HeavyRefreshGate {
    private var activeLightSessionCount = 0
    private var deferred: HeavyRefresh? = nil
    /// The heavy refresh that started last, until it gets past its pre-layout. A refresh or a light session that cancels
    /// it before then takes the pre-layout over. Otherwise, e.g. a window that was dragged would snap into place only
    /// once the whole refresh is done
    private var unfulfilled: (id: Int, refresh: HeavyRefresh)? = nil
    private var lastStartedId = 0

    /// Returns the refresh to start now. Nil if it waits for the light sessions
    mutating func schedule(_ refresh: HeavyRefresh) -> HeavyRefresh? {
        takeOverUnfulfilledPreLayout()
        let merged = deferred.map {
            HeavyRefresh(event: refresh.event, optimisticPreLayout: $0.optimisticPreLayout.merged(withNewer: refresh.optimisticPreLayout))
        } ?? refresh
        deferred = activeLightSessionCount > 0 ? merged : nil
        return activeLightSessionCount > 0 ? nil : merged
    }

    mutating func lightSessionStarted() {
        takeOverUnfulfilledPreLayout()
        activeLightSessionCount += 1
    }

    /// `trailingRefresh`: the refresh that the session asks for at its end. Nil if it doesn't, or if it didn't get there,
    /// e.g. it was cancelled. Returns the refresh to start now
    mutating func lightSessionEnded(trailingRefresh: RefreshSessionEvent?) -> HeavyRefresh? {
        activeLightSessionCount -= 1
        if let trailingRefresh { return schedule(HeavyRefresh(event: trailingRefresh, optimisticPreLayout: .no)) }
        if activeLightSessionCount > 0 { return nil }
        defer { deferred = nil }
        return deferred
    }

    /// The refresh that the gate returned starts. Returns its id. See: preLayoutDone
    mutating func started(_ refresh: HeavyRefresh) -> Int {
        lastStartedId += 1
        unfulfilled = refresh.optimisticPreLayout == .no ? nil : (lastStartedId, refresh)
        return lastStartedId
    }

    /// The refresh did its pre-layout, or got past it, or ended. It's no longer handed over to the next one
    mutating func preLayoutDone(_ id: Int) {
        if unfulfilled?.id == id { unfulfilled = nil }
    }

    /// The refresh that runs is cancelled, as the newer one replaces it. The one that runs next does its pre-layout
    private mutating func takeOverUnfulfilledPreLayout() {
        guard let unfulfilled else { return }
        self.unfulfilled = nil
        deferred = deferred.map {
            HeavyRefresh(event: $0.event, optimisticPreLayout: unfulfilled.refresh.optimisticPreLayout.merged(withNewer: $0.optimisticPreLayout))
        } ?? unfulfilled.refresh
    }
}

@MainActor
func scheduleCancellableCompleteRefreshSession(
    _ event: RefreshSessionEvent,
    optimisticallyPreLayoutWorkspaces: OptimisticPreLayout = .no,
) {
    activeRefreshTask?.cancel()
    if let refresh = heavyRefreshGate.schedule(HeavyRefresh(event: event, optimisticPreLayout: optimisticallyPreLayoutWorkspaces)) {
        startHeavyRefresh(refresh)
    }
}

@MainActor
private func startHeavyRefresh(_ refresh: HeavyRefresh) {
    activeRefreshTask?.cancel()
    let prev = activeRefreshTask
    let id = heavyRefreshGate.started(refresh)
    let waitState = signposter.beginInterval("heavyRefreshWait")
    activeRefreshTask = Task.startUnstructured { @MainActor in
        defer { heavyRefreshGate.preLayoutDone(id) }
        _ = await prev?.result
        signposter.endInterval("heavyRefreshWait", waitState)
        try checkCancellation(.cancellable)
        await runHeavyCompleteRefreshSession(
            refresh.event,
            assumeCancellable: true,
            optimisticallyPreLayoutWorkspaces: refresh.optimisticPreLayout,
            onPreLayoutDone: { heavyRefreshGate.preLayoutDone(id) },
        )
    }
}

/// `onPreLayoutDone`: the pre-layout ran, or isn't needed. Not called if the session is cancelled before
@MainActor
func runHeavyCompleteRefreshSession(
    _ event: RefreshSessionEvent,
    assumeCancellable: Bool,
    layoutWorkspaces shouldLayoutWorkspaces: Bool = true,
    optimisticallyPreLayoutWorkspaces: OptimisticPreLayout = .no,
    onPreLayoutDone: @MainActor () -> () = {},
) async {
    let state = signposter.beginInterval(#function, "event: \(event) axTaskLocalAppThreadToken: \(axTaskLocalAppThreadToken?.idForDebug)")
    defer { signposter.endInterval(#function, state) }
    if !TrayMenuModel.shared.isEnabled { return }
    let res = await Result {
        try await $refreshSessionEvent.withValue(event) {
            // Doesn't wait for the focus: the app can take a while to tell it, e.g. while it's still busy after a drag
            if optimisticallyPreLayoutWorkspaces == .yes {
                if shouldLayoutWorkspaces { try await layoutWorkspaces() }
                onPreLayoutDone()
                updateFocusedWindowBorder()
            }

            let nativeFocused = try await getNativeFocusedWindow(.cancellable)
            if let nativeFocused { try await debugWindowsIfRecording(nativeFocused, .cancellable) }
            updateFocusCache(nativeFocused)

            // Depends on the focus
            if case .ifFocusedWorkspaceHasWindowOf(let pid) = optimisticallyPreLayoutWorkspaces {
                if shouldLayoutWorkspaces && globalFocus.workspace.allLeafWindowsRecursive.contains(where: { $0.app.pid == pid }) {
                    try await layoutWorkspaces()
                }
                onPreLayoutDone()
            }

            await refreshModel_nonCancellable()
            // Update the border before querying every background app in `refresh()` and `normalizeLayoutReason()`,
            // so a slow background app can't delay the border on the newly focused or resized window
            updateFocusedWindowBorder()
            try await refresh()
            gcMonitors()
            refreshAutoDetectedSharedWindows(force: true)

            updateTrayText()
            SecureInputPanel.shared.refresh()
            let focusBeforeNormalizing = globalFocus.windowOrNil
            try await normalizeLayoutReason()
            // A window that came back from minimized can take the focus. See: normalizeLayoutReason
            if globalFocus.windowOrNil != focusBeforeNormalizing {
                moveStickyWindowsToVisibleWorkspaces()
                await checkOnFocusChangedCallbacks_nonCancellable()
                updateTrayText()
            }
            try await restoreDeskIfDisplaysChanged()
            if shouldLayoutWorkspaces {
                do {
                    let checkState = signposter.beginInterval("checkFramesOfAllWindows")
                    defer { signposter.endInterval("checkFramesOfAllWindows", checkState) }
                    try await MacApp.checkFramesOfAllWindows()
                }
                try await layoutWorkspaces()
                recordDeskState()
                checkMinimumSizesAfterLayout()
            }
            updateFocusedWindowBorder()
        }
    }
    switch res {
        case .success(()): break
        case .failure(let err as CancellationError): check(assumeCancellable, "Non cancellable refresh session was canceled: \(err) (\(type(of: err)))")
        case .failure(let err): die("Illegal error: \(err)")
    }
}

@MainActor
func runLightSession<T>(
    _ event: RefreshSessionEvent,
    _: RunSessionGuard,
    appSwitch: AppSwitchShortcut? = nil,
    shortcutKind: CmdKind? = nil,
    body: @MainActor () async throws -> T,
) async throws -> T {
    try appSwitch?.checkCurrent(at: .dispatch)
    let started = ContinuousClock.now
    let state = signposter.beginInterval(#function, "event: \(event) axTaskLocalAppThreadToken: \(axTaskLocalAppThreadToken?.idForDebug)")
    defer { signposter.endInterval(#function, state) }
    activeRefreshTask?.cancel() // Give priority to runSession
    heavyRefreshGate.lightSessionStarted()
    var trailingRefresh: RefreshSessionEvent? = nil
    defer {
        if let refresh = heavyRefreshGate.lightSessionEnded(trailingRefresh: trailingRefresh) { startHeavyRefresh(refresh) }
    }
    // The focus can't change while a window is dragged. Asking the app would wait for it, and it's slow to answer then.
    // The first tick of a drag by the edge of a tile comes before the window is known to be dragged
    let isDragging = isDraggingWindowWithMouse || (isLeftMouseButtonDown && windowGrabbedByEdge() != nil)
    return try await $refreshSessionEvent.withValue(event) {
        // The outgoing app can be busy for a while. The focus that is known counts then, rather than hold the session up.
        // When macOS already switched frontmost apps, allow a slightly longer timeout so slower Catalyst/Electron apps
        // (e.g. Messages) don't drop their focus update
        let focusTimeout: Duration? = isUnitTest
            ? nil
            : lightSessionFocusQueryTimeout(
                frontmostPid: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                currentFocusedPid: globalFocus.windowOrNil?.app.pid,
            )
        let nativeFocused = !isDragging ? try await getNativeFocusedWindow(timeout: focusTimeout) : nil
        try appSwitch?.checkCurrent(at: .focusQuery)
        if let nativeFocused {
            if let window = nativeFocused.value { try await debugWindowsIfRecording(window, .cancellable) }
            // Updating the focus cache itself can summon a pop-up or dismiss the new one.
            try appSwitch?.checkCurrent(at: .focusCache)
            updateFocusCache(nativeFocused.value)
        }
        if !isDragging { refreshAutoDetectedSharedWindows() }
        let focusBefore = globalFocus.windowOrNil

        await refreshModel_nonCancellable()
        try appSwitch?.checkCurrent(at: .modelRefresh)
        let commandStarted = ContinuousClock.now
        let result = try await body()
        let commandEnded = ContinuousClock.now
        await refreshModel_nonCancellable()

        let focusAfter = globalFocus.windowOrNil

        let pendingFocus = PendingNativeFocus(focusBefore: focusBefore, focusAfter: focusAfter)
        // The windows that the layout moves tell about it meanwhile. See: WindowFrameChangeChecks
        try await WindowFrameChangeChecks.held {
            if !event.isFocusFollowsMouse { try await layoutWorkspaces(focusing: pendingFocus) }
            pendingFocus.focusIfPending()
        }
        let layoutEnded = ContinuousClock.now
        let trayState = signposter.beginInterval("updateTrayText")
        updateTrayText()
        signposter.endInterval("updateTrayText", trayState)
        SecureInputPanel.shared.refresh()
        let borderState = signposter.beginInterval("updateFocusedWindowBorder")
        updateFocusedWindowBorder()
        signposter.endInterval("updateFocusedWindowBorder", borderState)
        if case .hotkeyBinding = event,
           let message = slowShortcutMessage(started: started, commandStarted: commandStarted, commandEnded: commandEnded,
                                             layoutEnded: layoutEnded, finished: .now, kind: shortcutKind)
        {
            eventLog(message)
        }
        // A drag gets one when the mouse button goes up. See: resetManipulatedWithMouseIfPossible
        if !event.isFocusFollowsMouse && !isDraggingWindowWithMouse { trailingRefresh = event }
        return result
    }
}

enum RunSessionGuard: Sendable {
    case forceRun

    @MainActor
    static var isServerEnabled: Self? { TrayMenuModel.shared.isEnabled ? forceRun : nil }
    @MainActor
    static func isServerEnabled(orIsEnableCommand command: (any Command)?) -> Self? {
        command is EnableCommand ? .forceRun : .isServerEnabled
    }
}

@MainActor
func refreshModel_nonCancellable() async {
    if refreshSessionEvent?.isFocusFollowsMouse == true {
        await checkOnFocusChangedCallbacks_nonCancellable()
    } else {
        Workspace.garbageCollectUnusedWorkspaces()
        Workspace.forceAssignWorkspaces()
        moveStickyWindowsToVisibleWorkspaces()
        await checkOnFocusChangedCallbacks_nonCancellable()
        normalizeContainers()
    }
}

@MainActor
private func refresh() async throws {
    // Garbage collect terminated apps and windows before working with all windows
    let mapping = try await MacApp
        .refreshAllAndGetAliveWindowIds(isScreenLocked: isScreenLocked())
    let aliveWindowIds = mapping.values.flatMap(\.keys).toSet()

    for window in MacWindow.allWindows {
        if !aliveWindowIds.contains(window.windowId) {
            window.lifeStatus = .dead
            window.garbageCollect(skipClosedWindowsCache: false)
        }
    }
    for (app, windows) in mapping {
        for (windowId, lifeStatus) in windows {
            let window = try await MacWindow.getOrRegister(windowId: windowId, macApp: app)
            if lifeStatus != .alive, window.lifeStatus == .alive { window.invalidateVisibility() }
            window.lifeStatus = lifeStatus
        }
    }

    // Garbage collect workspaces after apps, because workspaces contain apps.
    Workspace.garbageCollectUnusedWorkspaces()
}

func refreshObs(_: AXObserver, _ ax: AXUIElement, notif: CFString, _ refcon: UnsafeMutableRawPointer?) {
    let notif = notif as String
    // A destroyed AX element isn't safe to query. The observer runs on its app's thread and the subscription carries
    // the window number. An app-level focus notification has no window number.
    let pid = axTaskLocalAppThreadToken?.pid ?? ax.pid
    let nativeId = unsafe axRefconToNativeWindowId(refcon)
    Task.startUnstructured { @MainActor in
        if let nativeId, let pid, let window = Window.get(byNativeId: nativeId, pid: pid) as? MacWindow,
           let state = BorderVisibility(notification: notif) {
            window.invalidateVisibility(state)
        }
        if !TrayMenuModel.shared.isEnabled { return }
        if let pid { MacApp.allAppsMap[pid]?.resetAxRefreshBackoff() }
        if shouldInvalidateFocusedBorderOrder(forAxNotification: notif) {
            FocusedWindowBorder.shared.invalidateOrder()
        }
        scheduleCancellableCompleteRefreshSession(.ax(notif))
    }
}

enum OptimalHideCorner {
    case bottomLeftCorner, bottomRightCorner
}

/// The window that a session focused, for macOS to focus too: once, as soon as it's in place. See: layoutWorkspaces
@MainActor
final class PendingNativeFocus {
    private(set) var window: Window?
    private var didMoveToEmptyWorkspace: Bool
    private var hiddenPopupPids: Set<pid_t> = []

    /// Nothing to focus if the session didn't change the focus
    init(focusBefore: Window?, focusAfter: Window?) {
        // A pop-up handoff already issued native focus; only a confirmed activation can dismiss its predecessor.
        if let focusAfter, focusBefore != focusAfter, !PopupHandoff.isTarget(focusAfter) { window = focusAfter }
        didMoveToEmptyWorkspace = focusBefore != nil && focusAfter == nil
    }

    func recordHiddenPopupPids(_ pids: Set<pid_t>) {
        hiddenPopupPids.formUnion(pids)
    }

    func focusIfPending() {
        // Another session may have moved the focus while this one waited for the windows. The stale one must not take
        // the macOS focus back
        if let window, window == globalFocus.windowOrNil, !PopupHandoff.isTarget(window) {
            if let macWindow = window as? MacWindow {
                let (_, activePids) = hidePopups(
                    otherThan: macWindow.macApp,
                    excludingPids: hiddenPopupPids,
                    reason: "focus moved to \(macWindow.logDescription)",
                )
                if !activePids.isEmpty {
                    suppressFallbackActivationAfterPopupHide(hiddenPids: activePids, expectedFocusWindowId: window.windowId)
                }
            }
            window.nativeFocus() // syncFocusToMacOs
        } else if didMoveToEmptyWorkspace, globalFocus.windowOrNil == nil, !isDraggingWindowWithMouse {
            // E.g. focus-monitor from an active pop-up to an empty workspace on another monitor: the pop-up's workspace
            // stayed visible, so hideWindowsOfInvisibleWorkspaces did not visit it
            let (_, activePids) = hidePopups(
                otherThan: nil,
                excludingPids: hiddenPopupPids,
                reason: "workspace \(globalFocus.workspace.name) is empty",
            )
            if !activePids.isEmpty {
                suppressFallbackActivationAfterPopupHide(hiddenPids: activePids, expectedFocusWindowId: nil)
            }
        }
        window = nil
        didMoveToEmptyWorkspace = false
    }
}

/// What layoutWorkspaces does once the windows of the visible workspaces are asked to be in place, in this order
enum LayoutStep: Equatable {
    /// Only the focused window, when no windows are hidden: unrelated windows that are slow to move shouldn't delay the focus
    case waitForFocusedWindow
    /// After the hides are queued. Otherwise, macOS deactivates the outgoing app first, and the hide of its windows waits
    /// behind the work that the app does on deactivation
    case nativeFocus
    /// The focused window too. Otherwise, a fast app hides its windows before a slow one shows its own, and the desktop
    /// shows through
    case waitForShownWindows
    /// Doesn't wait for the windows to be hidden
    case hideWindows
}

func layoutStepsAfterShowingWindows(isFocusing: Bool, isHidingWindows: Bool) -> [LayoutStep] {
    if isHidingWindows {
        return [.waitForShownWindows, .hideWindows] + (isFocusing ? [.nativeFocus] : [])
    }
    return isFocusing ? [.waitForFocusedWindow, .hideWindows, .nativeFocus] : [.hideWindows]
}

/// Last visible workspace name laid out on each monitor, so `layoutWorkspaces` knows when a workspace switch occurred
/// and raises incoming windows above any kept-live window staying on an invisible workspace behind them
@MainActor private var lastLaidOutWorkspaceByMonitor: [Point: String] = [:]

@MainActor func resetLastLaidOutWorkspaceByMonitor() {
    lastLaidOutWorkspaceByMonitor = [:]
}

@MainActor
private func layoutWorkspaces(focusing pendingFocus: PendingNativeFocus? = nil) async throws {
    defer {
        // The tiles are read once the mouse goes down. The end of the drag lays the windows out again
        if !isDraggingWindowWithMouse {
            let publishState = signposter.beginInterval("publishResizableTiles")
            publishResizableTiles()
            signposter.endInterval("publishResizableTiles", publishState)
        }
    }
    if !TrayMenuModel.shared.isEnabled {
        for workspace in Workspace.all {
            workspace.allLeafWindowsRecursive.forEach { ($0 as! MacWindow).unhideFromCorner() } // todo as!
            try await workspace.layoutWorkspace() // Unhide tiling windows from corner
        }
        return
    }
    let monitors = globalUnsortedMonitorInfos
    var monitorToOptimalHideCorner: [Point: OptimalHideCorner] = [:]
    for monitor in monitors {
        let xOff = monitor.width * 0.1
        let yOff = monitor.height * 0.1
        // brc = bottomRightCorner
        let brc1 = monitor.rect.bottomRightCorner + Point(x: 2, y: -yOff)
        let brc2 = monitor.rect.bottomRightCorner + Point(x: -xOff, y: 2)
        let brc3 = monitor.rect.bottomRightCorner + Point(x: 2, y: 2)

        // blc = bottomLeftCorner
        let blc1 = monitor.rect.bottomLeftCorner + Point(x: -2, y: -yOff)
        let blc2 = monitor.rect.bottomLeftCorner + Point(x: xOff, y: 2)
        let blc3 = monitor.rect.bottomLeftCorner + Point(x: -2, y: 2)

        func contains(_ monitor: MonitorInfo, _ point: Point) -> Int { monitor.rect.contains(point) ? 1 : 0 }
        let important = 10

        let corner: OptimalHideCorner =
            monitors.sumOfInt { contains($0, blc1) + contains($0, blc2) + important * contains($0, blc3) } <
            monitors.sumOfInt { contains($0, brc1) + contains($0, brc2) + important * contains($0, brc3) }
            ? .bottomLeftCorner
            : .bottomRightCorner
        monitorToOptimalHideCorner[monitor.rect.topLeftCorner] = corner
    }

    // to reduce flicker, first unhide visible workspaces, then hide invisible ones
    var shownWindows: [MacWindow] = []
    var tiledPopupsToUnhide: [(window: MacWindow, workspaceName: String)] = []
    var monitorsWithWorkspaceChangeOrUnhide: Set<Point> = []
    let currentMonitorKeys = Set(monitors.map(\.rect.topLeftCorner))
    lastLaidOutWorkspaceByMonitor = lastLaidOutWorkspaceByMonitor.filter { currentMonitorKeys.contains($0.key) }
    for monitor in monitors {
        let monitorKey = monitor.rect.topLeftCorner
        let workspace = monitor.visibleWorkspace
        if lastLaidOutWorkspaceByMonitor[monitorKey] != workspace.name {
            monitorsWithWorkspaceChangeOrUnhide.insert(monitorKey)
            lastLaidOutWorkspaceByMonitor[monitorKey] = workspace.name
        }
        let hiddenTiledOnWorkspace = workspace.allLeafWindowsRecursive
            .filter(\.isTiledPopupHiddenForInvisibleWorkspace)
            .map { $0 as! MacWindow } // todo as!
        if !hiddenTiledOnWorkspace.isEmpty {
            for window in hiddenTiledOnWorkspace {
                tiledPopupsToUnhide.append((window, workspace.name))
            }
            if !config.automaticallyUnhideMacosHiddenApps {
                for pid in Set(hiddenTiledOnWorkspace.map(\.app.pid)) {
                    try? await syncWindowsOfApp(pid: pid, isHidden: false)
                }
            }
        }
        let windows = workspace.allLeafWindowsRecursive.map { $0 as! MacWindow } // todo as!
        let visibleWindows = windows.filter { !$0.isHiddenPopup }
        var knownFloatingRects: [OpaqueWindowId: Rect] = [:]
        var didUnhideAny = false
        for window in visibleWindows {
            if window.isHiddenInCorner { didUnhideAny = true }
            if let rect = window.unhideFromCorner() { knownFloatingRects[window.windowId] = rect }
        }
        if didUnhideAny {
            monitorsWithWorkspaceChangeOrUnhide.insert(monitorKey)
        }
        try await workspace.layoutWorkspace(knownFloatingRects: knownFloatingRects)
        shownWindows += visibleWindows
    }
    if !tiledPopupsToUnhide.isEmpty {
        // Frames are already queued above; wait briefly before unhiding so windows appear in place
        await MacApp.waitForFrames(of: tiledPopupsToUnhide.map(\.window), timeout: .milliseconds(150))
        var unhiddenPids: Set<pid_t> = []
        for (window, workspaceName) in tiledPopupsToUnhide {
            let app = window.macApp
            guard shouldAutoUnhideTiledPopupOnVisibleWorkspace(window) else { continue }
            clearTiledPopupHiddenForInvisibleWorkspace(pid: app.pid)
            if app.isAppHidden && unhiddenPids.insert(app.pid).inserted {
                app.unhideApp()
                eventLog("Pop-up \(window.logDescription) shown back on workspace \(workspaceName)")
            }
        }
    }
    let focusedAppPid = globalFocus.windowOrNil?.app.pid
    let keptOpenPopupPids = keptOpenPopupPidsRightNow()
    let monitorsWithInvisibleKeptLive: Set<Point> = Set(
        Workspace.all.compactMap { workspace -> Point? in
            guard !workspace.isVisible else { return nil }
            let hasKeptLive = workspace.allLeafWindowsRecursive.contains {
                $0.isKeptLive && ($0 as? MacWindow)?.isHiddenInCorner != true
            }
            return hasKeptLive ? workspace.workspaceMonitorInfo.rect.topLeftCorner : nil
        },
    )
    let isHidingWindows = Workspace.all.contains { workspace in
        !workspace.isVisible && workspace.allLeafWindowsRecursive.contains {
            let isScratchpad = $0.scratchpad != nil
            return switch actionForWindowOnInvisibleWorkspace(
                isInHiddenAppsContainer: $0.parent is MacosHiddenAppsWindowsContainer,
                isAppHidden: $0.app.isAppHidden,
                isScratchpad: isScratchpad,
                isFocusedApp: focusedAppPid == $0.app.pid,
                isPopupKeptOpen: isScratchpad && keptOpenPopupPids.contains($0.app.pid),
                isKeptLive: $0.isKeptLive,
            ) {
                case .skip: false
                case .hidePopupApp: true
                case .hideInCorner: !$0.isHiddenInCorner
            }
        }
    }
    // When an invisible workspace on the same monitor holds a kept-live window (staying at its normal on-screen frame),
    // raise incoming visible-workspace windows in background so unfocused incoming windows sit cleanly in front of it
    var backgroundRaises: [(job: RunLoopJob, completion: FrameCompletion)] = []
    if !monitorsWithInvisibleKeptLive.isEmpty {
        let pendingTargetId = pendingFocus?.window?.windowId
        let focusedWindowId = pendingTargetId ?? globalFocus.windowOrNil?.windowId
        for monitor in monitors {
            let monitorKey = monitor.rect.topLeftCorner
            guard monitorsWithInvisibleKeptLive.contains(monitorKey),
                  monitorsWithWorkspaceChangeOrUnhide.contains(monitorKey)
            else { continue }
            let incoming = monitor.visibleWorkspace.allLeafWindowsRecursive
                .compactMap { $0 as? MacWindow }
                .filter { window in
                    guard !window.isHiddenPopup, window.windowId != pendingTargetId else { return false }
                    // Don't raise buried tabs of an accordion container above its active child
                    if let tilingParent = window.parent as? TilingContainer,
                       tilingParent.layout == .accordion,
                       tilingParent.mostRecentChild !== window
                    {
                        return false
                    }
                    return true
                }
            // Raise unfocused tiles first, then unfocused floating windows, then focused (if not handled by preHideRaise)
            let unfocused = incoming.filter { $0.windowId != focusedWindowId }
            let focused = incoming.filter { $0.windowId == focusedWindowId }
            let orderedIncoming = unfocused.filter { !$0.isFloating } + unfocused.filter(\.isFloating) + focused
            for window in orderedIncoming {
                if let raise = window.macApp.raiseInBackground(window.windowId) {
                    backgroundRaises.append(raise)
                }
            }
        }
    }
    defer { backgroundRaises.forEach { $0.job.cancel() } }
    // When another incoming window overlaps the focused one (e.g. an accordion or floating window), or a kept-live window
    // stays behind on an invisible workspace of the same monitor, raise the focused window on its AX thread before hiding
    // outgoing windows / activating so no background window flashes in front of it
    let needsPreHideRaiseForKeptLive = !backgroundRaises.isEmpty
        || (pendingFocus?.window?.nodeWorkspace.map {
            let key = $0.workspaceMonitorInfo.rect.topLeftCorner
            return monitorsWithInvisibleKeptLive.contains(key) && monitorsWithWorkspaceChangeOrUnhide.contains(key)
        } == true)
    let preHideRaise: (job: RunLoopJob, completion: FrameCompletion)? =
        if let target = pendingFocus?.window as? MacWindow,
           (isHidingWindows && shouldRaiseBeforeHide(target, shownWindows: shownWindows)) || needsPreHideRaiseForKeptLive
        {
            target.macApp.raiseWithoutActivating(target.windowId)
        } else {
            nil
        }
    defer { preHideRaise?.job.cancel() }
    let timeout = ContinuousClock.now + .milliseconds(200)
    let steps = layoutStepsAfterShowingWindows(isFocusing: pendingFocus?.window != nil, isHidingWindows: isHidingWindows)
    var didWaitForRaises = false
    for step in steps {
        switch step {
            case .waitForFocusedWindow:
                if let window = pendingFocus?.window as? MacWindow {
                    let s = signposter.beginInterval("waitForFocusedWindow")
                    let extras = backgroundRaises + (preHideRaise.map { [$0] } ?? [])
                    await MacApp.waitForFrames(of: [window], alsoWaitingFor: extras, timeout: timeout - ContinuousClock.now)
                    backgroundRaises.forEach { $0.job.cancel() }
                    preHideRaise?.job.cancel()
                    didWaitForRaises = true
                    signposter.endInterval("waitForFocusedWindow", s)
                }
            case .nativeFocus:
                let s = signposter.beginInterval("nativeFocus")
                pendingFocus?.focusIfPending()
                signposter.endInterval("nativeFocus", s)
            case .waitForShownWindows:
                let s = signposter.beginInterval("waitForShownWindows")
                let extras = backgroundRaises + (preHideRaise.map { [$0] } ?? [])
                await MacApp.waitForFrames(of: shownWindows, alsoWaitingFor: extras, timeout: timeout - ContinuousClock.now)
                backgroundRaises.forEach { $0.job.cancel() }
                preHideRaise?.job.cancel()
                didWaitForRaises = true
                signposter.endInterval("waitForShownWindows", s)
            case .hideWindows:
                let s = signposter.beginInterval("hideWindows")
                let hiddenPopupPids = try await hideWindowsOfInvisibleWorkspaces(
                    monitorToOptimalHideCorner,
                    expectedFocusWindowId: pendingFocus?.window?.windowId,
                )
                pendingFocus?.recordHiddenPopupPids(hiddenPopupPids)
                signposter.endInterval("hideWindows", s)
        }
    }
    if !didWaitForRaises && !backgroundRaises.isEmpty {
        await MacApp.waitForFrames(of: [], alsoWaitingFor: backgroundRaises, timeout: timeout - ContinuousClock.now)
    }
    CornerRestore.verify(shownWindows)
}

/// Whether `target` overlaps another window shown on the same workspace (e.g. an accordion container or overlapping
/// floating windows), so raising `target` before hiding the outgoing workspace prevents that window from flashing in
/// front of `target`
@MainActor
func shouldRaiseBeforeHide(_ target: Window, shownWindows: [Window]) -> Bool {
    guard shownWindows.contains(where: { $0.windowId == target.windowId }),
          let targetWorkspace = target.nodeWorkspace
    else { return false }
    let otherRects = shownWindows
        .filter { $0.windowId != target.windowId && $0.nodeWorkspace == targetWorkspace }
        .map(expectedLayoutRect(of:))
    return overlapsAnyRect(expectedLayoutRect(of: target), others: otherRects)
}

/// Whether another window on the same workspace can cover `target`. A `nil` rect (e.g. fullscreen or an unobserved
/// floating window) is treated conservatively as overlapping
func overlapsAnyRect(_ target: Rect?, others: [Rect?]) -> Bool {
    guard !others.isEmpty else { return false }
    guard let target else { return true }
    return others.contains { other in other.map { target.intersects($0) } ?? true }
}

@MainActor
private func expectedLayoutRect(of window: Window) -> Rect? {
    if let slot = window.lastAppliedLayoutPhysicalRect {
        return Rect(
            topLeftX: slot.topLeftX,
            topLeftY: slot.topLeftY,
            width: max(slot.width, window.learnedMinimumSize.width),
            height: max(slot.height, window.learnedMinimumSize.height),
        )
    }
    return window.lastObservedFloatingRect
}

/// What AeroSpace does to a window on an invisible workspace. See: hideWindowsOfInvisibleWorkspaces
enum InvisibleWorkspaceWindowAction: Equatable {
    /// Leave the window's frame alone: its app is already hidden by macOS, or it's a pop-up of the focused app
    /// (pop-ups are hidden via macOS app hide, never corner-hidden, because Chromium clamps corner coordinates)
    case skip
    /// A pop-up app that is still shown and not focused: hide the app instead of corner-hiding
    case hidePopupApp
    /// Move the window into a corner of its monitor
    case hideInCorner
}

func actionForWindowOnInvisibleWorkspace(
    isInHiddenAppsContainer: Bool,
    isAppHidden: Bool,
    isScratchpad: Bool,
    isFocusedApp: Bool,
    isPopupKeptOpen: Bool = false,
    isKeptLive: Bool = false,
) -> InvisibleWorkspaceWindowAction {
    if isInHiddenAppsContainer || isAppHidden || isKeptLive { return .skip }
    if isScratchpad {
        if isPopupKeptOpen { return .hideInCorner }
        return isFocusedApp ? .skip : .hidePopupApp
    }
    return .hideInCorner
}

@MainActor
private func hideWindowsOfInvisibleWorkspaces(
    _ monitorToOptimalHideCorner: [Point: OptimalHideCorner],
    expectedFocusWindowId: OpaqueWindowId?,
) async throws -> Set<pid_t> {
    let focusedAppPid = globalFocus.windowOrNil?.app.pid
    let keptOpenPopupPids = keptOpenPopupPidsRightNow()
    var toHide: [(window: MacWindow, workspace: Workspace, corner: OptimalHideCorner)] = []
    var popupsToHide: [MacWindow] = []
    for workspace in Workspace.all where !workspace.isVisible {
        let corner = monitorToOptimalHideCorner[workspace.workspaceMonitorInfo.rect.topLeftCorner] ?? .bottomRightCorner
        for node in workspace.allLeafWindowsRecursive {
            let window = node as! MacWindow // todo as!
            let isScratchpad = window.scratchpad != nil
            switch actionForWindowOnInvisibleWorkspace(
                isInHiddenAppsContainer: window.parent is MacosHiddenAppsWindowsContainer,
                isAppHidden: window.macApp.isAppHidden,
                isScratchpad: isScratchpad,
                isFocusedApp: focusedAppPid == window.app.pid,
                isPopupKeptOpen: isScratchpad && keptOpenPopupPids.contains(window.app.pid),
                isKeptLive: window.isKeptLive,
            ) {
                case .skip: break
                case .hidePopupApp:
                    popupsToHide.append(window)
                case .hideInCorner:
                    toHide.append((window, workspace, corner))
            }
        }
    }
    // The frames of the windows that are yet to be hidden. Asking the window server takes a while, so only the windows
    // whose frames aren't known are asked for, all in one request
    var knownRects: [OpaqueWindowId: Rect] = [:]
    var nativeWindowIdsToAskFor: [UInt32] = []
    for (window, _, corner) in toHide where !window.macApp.hasPendingFrameChange(window.windowId) {
        if window.isHiddenInCorner {
            // Only the bottom left corner depends on the window's size. See: MacWindow.hideInCorner
            guard corner == .bottomLeftCorner, window.macApp.settledRect(window.windowId) == nil else { continue }
        } else if let known = knownRectBeforeHide(
            isFloating: window.isFloating,
            settled: window.macApp.settledRect(window.windowId),
            slot: window.lastAppliedLayoutPhysicalRect,
            minimumWidth: window.learnedMinimumSize.width,
            corner: corner,
        ) {
            knownRects[window.windowId] = known
            continue
        }
        if let nativeWindowId = window.macApp.nativeWindowId(of: window.windowId) {
            nativeWindowIdsToAskFor.append(nativeWindowId)
        }
    }
    // The windows' sizes are kept for when they're shown again
    let rects = windowServerRectsOfUnscaledWindows(nativeWindowIdsToAskFor)
    for (window, workspace, corner) in toHide {
        let prefetchedRect = knownRects[window.windowId] ?? window.macApp.nativeWindowId(of: window.windowId).flatMap { rects[$0] }
        try await window.hideInCorner(corner, on: workspace, prefetchedRect: prefetchedRect)
    }
    // Hide unhidden pop-ups right before `.nativeFocus` activates the incoming window, so active pop-ups hide instantly.
    // Revalidate after the await loop above in case another session summoned or focused the pop-up meanwhile, and
    // deduplicate by PID only after a live window passes validation
    let currentFocusedAppPid = globalFocus.windowOrNil?.app.pid
    let currentKeptOpenPopupPids = keptOpenPopupPidsRightNow()
    var hiddenPopupPids: Set<pid_t> = []
    var hiddenActivePopupPids: Set<pid_t> = []
    for window in popupsToHide {
        let app = window.macApp
        let isScratchpad = window.scratchpad != nil
        guard !hiddenPopupPids.contains(app.pid),
              window.lifeStatus == .alive,
              let currentWorkspace = window.nodeWorkspace, !currentWorkspace.isVisible,
              actionForWindowOnInvisibleWorkspace(
                  isInHiddenAppsContainer: window.parent is MacosHiddenAppsWindowsContainer,
                  isAppHidden: app.isAppHidden,
                  isScratchpad: isScratchpad,
                  isFocusedApp: currentFocusedAppPid == app.pid,
                  isPopupKeptOpen: isScratchpad && currentKeptOpenPopupPids.contains(app.pid),
                  isKeptLive: window.isKeptLive,
              ) == .hidePopupApp
        else { continue }
        let result = hidePopupApp(app, reason: "workspace \(currentWorkspace.name) is not visible")
        if result.didHide {
            hiddenPopupPids.insert(app.pid)
            if result.wasActive { hiddenActivePopupPids.insert(app.pid) }
        }
    }
    if !hiddenActivePopupPids.isEmpty {
        suppressFallbackActivationAfterPopupHide(hiddenPids: hiddenActivePopupPids, expectedFocusWindowId: expectedFocusWindowId)
    }
    return hiddenPopupPids
}

/// The frame of a window that is about to be hidden in the corner, if it's known without asking the window server.
/// `settled`: see MacApp.settledRect. `slot`: where the last layout put a tiling window
func knownRectBeforeHide(isFloating: Bool, settled: Rect?, slot: Rect?, minimumWidth: CGFloat, corner: OptimalHideCorner) -> Rect? {
    if let settled { return settled }
    // A window that is wider than its slot sticks out of it. Only the bottom left corner depends on the window's width
    guard !isFloating, let slot, corner == .bottomRightCorner || minimumWidth <= slot.width + 1 else { return nil }
    return slot
}

@MainActor
private func normalizeContainers() {
    // Can't do it only for visible workspace because most of the commands support --window-id and --workspace flags
    for workspace in Workspace.all {
        workspace.normalizeContainers()
    }
}
