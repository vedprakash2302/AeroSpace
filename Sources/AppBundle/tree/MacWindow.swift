import AppKit
import Common

final class MacWindow: Window {
    let macApp: MacApp
    private var prevUnhiddenProportionalPositionInsideWorkspaceRect: Point?
    @MainActor var borderVisibility = BorderVisibility.unverified
    @MainActor var cornerRestore: CornerRestore?

    @MainActor func invalidateVisibility(_ state: BorderVisibility? = nil) {
        if let state, borderVisibility != .destroyed {
            borderVisibility = state
        } else {
            borderVisibility.invalidate()
        }
        cornerRestore = nil
        FocusedWindowBorder.shared.hide(ifTarget: self)
    }

    @MainActor static func invalidateAllVisibility() {
        FocusedWindowBorder.shared.hide()
        for window in allWindowsMap.values {
            window.cornerRestore = nil
            window.borderVisibility.invalidate()
        }
    }

    @MainActor private init(
        _ id: OpaqueWindowId,
        _ actor: MacApp,
        lastFloatingSize: CGSize?,
        parent: NonLeafTreeNodeObject,
        adaptiveWeight: CGFloat,
        index: Int,
    ) {
        self.macApp = actor
        super.init(id: id, actor, lastFloatingSize: lastFloatingSize, parent: parent, adaptiveWeight: adaptiveWeight, index: index)
    }

    @MainActor static var allWindowsMap: [OpaqueWindowId: MacWindow] = [:]
    @MainActor static var allWindows: [MacWindow] { Array(allWindowsMap.values) }

    @MainActor
    @discardableResult
    static func getOrRegister(windowId: OpaqueWindowId, macApp: MacApp) async throws -> MacWindow {
        if let existing = allWindowsMap[windowId] { return existing }
        let rect = try await macApp.getAxRect(windowId, .cancellable)
        let data = try await unbindAndGetBindingDataForNewWindow(
            windowId,
            macApp,
            isStartup
                ? (rect?.center.monitorApproximation ?? mainMonitorInfo).visibleWorkspace
                : globalFocus.workspace,
            window: nil,
            .cancellable,
        )

        // atomic synchronous section
        if let existing = allWindowsMap[windowId] { return existing }
        let window = MacWindow(windowId, macApp, lastFloatingSize: rect?.size, parent: data.parent, adaptiveWeight: data.adaptiveWeight, index: data.index)
        allWindowsMap[windowId] = window
        if let appKey = macApp.rawAppBundleId {
            window.learnedMinimumSize = startingMinimumSize(remembered: rememberedMinimumSize(appKey: appKey), windowSize: rect?.size)
        }

        try await debugWindowsIfRecording(window, .cancellable)
        if try await !restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: window) {
            await runOnWindowDetected(ifConventional: window)
        }
        return window
    }

    // var description: String {
    //     let description = [
    //         ("title", title),
    //         ("role", axWindow.get(Ax.roleAttr)),
    //         ("subrole", axWindow.get(Ax.subroleAttr)),
    //         ("identifier", axWindow.get(Ax.identifierAttr)),
    //         ("modal", axWindow.get(Ax.modalAttr).map { String($0) } ?? ""),
    //         ("windowId", String(windowId)),
    //     ].map { "\($0.0): '\(String(describing: $0.1))'" }.joined(separator: ", ")
    //     return "Window(\(description))"
    // }

    func isWindowHeuristic(_ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> Bool { // todo cache
        try await macApp.isWindowHeuristic(windowId, windowLevel, cm)
    }

    func isDialogHeuristic(_ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> Bool { // todo cache
        try await macApp.isDialogHeuristic(windowId, windowLevel, cm)
    }

    func dumpAxInfo(_ cm: CancellationMode) async throws -> [String: Json] {
        try await macApp.dumpWindowAxInfo(windowId: windowId, cm)
    }

    @MainActor func getWindowLevel(_ cm: CancellationMode) async throws -> MacOsWindowLevel? {
        try await macApp.getWindowLevel(windowId, cm)
    }

    func setNativeFullscreen(_ value: Bool) {
        macApp.setNativeFullscreen(windowId, value)
    }

    @MainActor
    override func setNativeMinimized(_ value: Bool) {
        if value { invalidateVisibility(.minimized) }
        macApp.setNativeMinimized(windowId, value)
    }

    // skipClosedWindowsCache is an optimization when it's definitely not necessary to cache closed window.
    //                        If you are unsure, it's better to pass `false`
    @MainActor
    func garbageCollect(skipClosedWindowsCache: Bool) {
        if MacWindow.allWindowsMap.removeValue(forKey: windowId) == nil {
            return
        }
        PopupHandoff.cancelIfTarget(self)
        invalidateVisibility(.destroyed)
        if !skipClosedWindowsCache { cacheClosedWindowIfNeeded() }
        markWindowAsReallyClosedIfScreenIsUnlocked(windowId)
        // While the screen is locked, windows only seem closed. See: closedWindowsCache
        if !isScreenLocked() { rememberTileOfClosedWindow(self) }
        let wasKeptOpenPopup = isKeptOpenPopup
        let parent = unbindFromParent().parent
        let deadWindowWorkspace = parent.nodeWorkspace
        let focus = globalFocus
        if let deadWindowWorkspace, deadWindowWorkspace == focus.workspace ||
            deadWindowWorkspace == prevFocusedWorkspace && prevFocusedWorkspaceDate.distance(to: .now) < 1
        {
            switch parent.cases {
                case .tilingContainer, .floatingWindowsContainer, .macosHiddenAppsWindowsContainer, .macosFullscreenWindowsContainer:
                    let deadWindowFocus = deadWindowWorkspace.toLiveFocus()
                    _ = setFocus(to: deadWindowFocus)
                    // Guard against "Apple Reminders popup" bug: https://github.com/nikitabobko/AeroSpace/issues/201
                    if focus.windowOrNil?.app.pid != app.pid {
                        // Force focus to fix macOS annoyance with focused apps without windows.
                        //   https://github.com/nikitabobko/AeroSpace/issues/65
                        deadWindowFocus.windowOrNil?.nativeFocus()
                    }
                case .macosPopupWindowsContainer, // Don't switch back on popup destruction
                     .workspace, // Workspace is invalid parent for windows
                     .monitor, // Monitor is invalid parent for windows
                     .workspacesContainer, // WorkspacesContainer is invalid parent for windows
                     .macosMinimizedWindowsContainer: // Don't switch back on minimized windows destruction
                    break
            }
        }
        recheckPopupKeepOpenAfterWindowRemoved(windowId: windowId, app: macApp, wasKeptOpenPopup: wasKeptOpenPopup)
    }

    override func getTitle(_ cm: CancellationMode) async throws -> String { try await macApp.getAxTitle(windowId, cm) ?? "" }

    override func isMacosFullscreen(_ cm: CancellationMode) async throws -> Bool { try await macApp.isMacosNativeFullscreen(windowId, cm) == true }
    override func isMacosMinimized(_ cm: CancellationMode) async throws -> Bool { try await macApp.isMacosNativeMinimized(windowId, cm) == true }
    override func getMacosWindowNativeState(_ cm: CancellationMode) async throws -> MacosWindowNativeState? {
        try await macApp.getMacosWindowNativeState(windowId, cm)
    }

    @MainActor override func nativeFocus() {
        macApp.nativeFocus(windowId)
    }

    override func closeAxWindow() {
        garbageCollect(skipClosedWindowsCache: true)
        macApp.closeAndUnregisterAxWindow(windowId)
    }

    // todo it's part of the window layout and should be moved to layoutRecursive.swift
    /// `prefetchedRect`: the window's frame from the window server, asked for along with the frames of other windows
    @MainActor
    func hideInCorner(_ corner: OptimalHideCorner, on workspace: Workspace, prefetchedRect: Rect? = nil) async throws {
        guard canHideInCorner(on: workspace), let nodeMonitorInfo else { return }
        var knownRect: Rect? = nil
        // Don't accidentally override prevUnhiddenEmulationPosition in case of subsequent `hideInCorner` calls
        if !isHiddenInCorner {
            let rect: Rect?
            if let prefetchedRect, !macApp.hasPendingFrameChange(windowId) {
                rect = prefetchedRect
            } else {
                rect = try await getQuickRect(.cancellable, toKeep: true)
                guard canHideInCorner(on: workspace), !isHiddenInCorner else { return }
            }
            guard let windowRect = rect else { return }
            knownRect = windowRect
            invalidateVisibility()
            let topLeftCorner = windowRect.topLeftCorner
            let monitorRect = windowRect.center.monitorApproximation.rect // Similar to layoutFloatingWindow. Non idempotent
            let absolutePoint = topLeftCorner - monitorRect.topLeftCorner
            prevUnhiddenProportionalPositionInsideWorkspaceRect =
                Point(x: absolutePoint.x / monitorRect.width, y: absolutePoint.y / monitorRect.height)
            if isFloating { lastFloatingSize = windowRect.size }
        }
        let p: Point
        switch corner {
            case .bottomLeftCorner:
                // A window that is hidden already isn't asked about again, e.g. on every refresh
                let size: CGSize?
                if let knownSize = knownRect?.size ?? macApp.settledRect(windowId)?.size {
                    size = knownSize
                } else if let prefetchedRect, !macApp.hasPendingFrameChange(windowId) {
                    size = prefetchedRect.size
                } else {
                    size = try await getQuickRect(.cancellable, toKeep: true)?.size
                    guard canHideInCorner(on: workspace), isHiddenInCorner else { return }
                }
                guard let s = size else { fallthrough }
                // Zoom will jump off if you do one pixel offset https://github.com/nikitabobko/AeroSpace/issues/527
                // todo this ad hoc won't be necessary once I implement optimization suggested by Zalim
                let onePixelOffset = macApp.appId == .zoom ? .zero : Point(x: 1, y: -1)
                p = nodeMonitorInfo.visibleRect.bottomLeftCorner + onePixelOffset + Point(x: -s.width, y: 0)
            case .bottomRightCorner:
                // Zoom will jump off if you do one pixel offset https://github.com/nikitabobko/AeroSpace/issues/527
                // todo this ad hoc won't be necessary once I implement optimization suggested by Zalim
                let onePixelOffset = macApp.appId == .zoom ? .zero : Point(x: 1, y: 1)
                p = nodeMonitorInfo.visibleRect.bottomRightCorner - onePixelOffset
        }
        macApp.setAxFrame(windowId, p, nil, isCornerHide: true, previousRect: knownRect)
    }

    /// Returns the frame that a floating window gets, if it's known. The layout doesn't need to ask the app for it then
    @MainActor
    @discardableResult
    func unhideFromCorner() -> Rect? {
        guard let prevUnhiddenProportionalPositionInsideWorkspaceRect else { return nil }
        guard let nodeWorkspace else { return nil } // hiding only makes sense for workspace windows
        guard let parent else { return nil }

        var floatingRect: Rect? = nil
        var floatingPosition: Point?
        switch getChildParentRelation(child: self, parent: parent) {
            // Just a small optimization to avoid unnecessary AX calls for non floating windows
            // Tiling windows should be unhidden with layoutRecursive anyway
            case .floatingWindow:
                let workspaceRect = nodeWorkspace.workspaceMonitorInfo.rect
                var newX = workspaceRect.topLeftX + workspaceRect.width * prevUnhiddenProportionalPositionInsideWorkspaceRect.x
                var newY = workspaceRect.topLeftY + workspaceRect.height * prevUnhiddenProportionalPositionInsideWorkspaceRect.y
                // todo we probably should replace lastFloatingSize with proper floating window sizing
                // https://github.com/nikitabobko/AeroSpace/issues/1519
                let windowWidth = lastFloatingSize?.width ?? 0
                let windowHeight = lastFloatingSize?.height ?? 0
                newX = newX.coerce(in: workspaceRect.minX ... max(workspaceRect.minX, workspaceRect.maxX - windowWidth))
                newY = newY.coerce(in: workspaceRect.minY ... max(workspaceRect.minY, workspaceRect.maxY - windowHeight))

                floatingPosition = Point(x: newX, y: newY)
                setAxFrame(floatingPosition, nil)
                if let lastFloatingSize {
                    floatingRect = Rect(topLeftX: newX, topLeftY: newY, width: lastFloatingSize.width, height: lastFloatingSize.height)
                    lastObservedFloatingRect = floatingRect
                }
            case .macosNativeFullscreenWindow, .macosNativeHiddenAppWindow, .macosNativeMinimizedWindow,
                 .macosPopupWindow, .tiling, .rootTilingContainer, .shimContainerRelation: break
        }

        self.prevUnhiddenProportionalPositionInsideWorkspaceRect = nil
        if nodeWorkspace.isVisible, TrayMenuModel.shared.isEnabled, isFloating || parent is TilingContainer {
            borderVisibility.invalidate()
            cornerRestore = CornerRestore(workspace: nodeWorkspace, floatingPosition: floatingPosition)
        }
        return floatingRect
    }

    override var isHiddenInCorner: Bool {
        prevUnhiddenProportionalPositionInsideWorkspaceRect != nil
    }

    /// The frame that a floating window hidden in the corner will get once it's unhidden. See ``unhideFromCorner``
    @MainActor
    func floatingFrameAfterUnhide(monitorRect: Rect) -> Rect? {
        guard let p = prevUnhiddenProportionalPositionInsideWorkspaceRect, let size = lastFloatingSize else { return nil }
        return Rect(
            topLeftX: monitorRect.topLeftX + monitorRect.width * p.x,
            topLeftY: monitorRect.topLeftY + monitorRect.height * p.y,
            width: size.width,
            height: size.height,
        )
    }

    /// Moves a floating window to `rect`. If the window is hidden in the corner, the frame is applied once it's unhidden
    @MainActor
    func restoreFloatingFrame(_ rect: Rect, monitorRect: Rect, from: Rect? = nil) {
        lastFloatingSize = rect.size
        if isHiddenInCorner {
            prevUnhiddenProportionalPositionInsideWorkspaceRect = Point(
                x: (rect.topLeftX - monitorRect.topLeftX) / monitorRect.width,
                y: (rect.topLeftY - monitorRect.topLeftY) / monitorRect.height,
            )
        } else {
            lastObservedFloatingRect = rect
            macApp.setAxFrame(windowId, rect.topLeftCorner, rect.size, previousRect: from)
        }
    }

    /// Moves a floating window to `rect` on a visible workspace. A window that waits in the corner goes there right away,
    /// rather than back to where it was once it's unhidden from the corner. See: unhideFromCorner
    @MainActor
    func placeOnVisibleWorkspace(_ rect: Rect) {
        FocusedWindowBorder.shared.willPlaceFloatingWindow(self, at: rect)
        if isHiddenInCorner, let nodeWorkspace {
            cornerRestore = CornerRestore(workspace: nodeWorkspace, floatingPosition: rect.topLeftCorner)
        }
        prevUnhiddenProportionalPositionInsideWorkspaceRect = nil
        lastFloatingSize = rect.size
        lastObservedFloatingRect = rect
        setAxFrame(rect.topLeftCorner, rect.size)
    }

    override func getAxSize(_ cm: CancellationMode) async throws -> CGSize? {
        try await macApp.getAxSize(windowId, cm)
    }

    /// Moves a floating window to `rect` on `workspace`. If the workspace isn't visible, the window gets there once it's
    /// shown
    @MainActor
    /// `from`: where the window is, if it's known. See: FrameState.previousRect
    func placeFloatingWindow(_ rect: Rect, on workspace: Workspace, from: Rect? = nil) {
        let monitorRect = workspace.workspaceMonitorInfo.rect
        if workspace.isVisible {
            restoreFloatingFrame(rect, monitorRect: monitorRect, from: isHiddenInCorner ? nil : from)
            return
        }
        lastFloatingSize = rect.size
        // Where unhideFromCorner puts it
        prevUnhiddenProportionalPositionInsideWorkspaceRect = Point(
            x: (rect.topLeftX - monitorRect.topLeftX) / monitorRect.width,
            y: (rect.topLeftY - monitorRect.topLeftY) / monitorRect.height,
        )
        setAxFrame(nil, rect.size)
    }

    override func setAxFrame(_ topLeft: Point?, _ size: CGSize?) {
        macApp.setAxFrame(windowId, topLeft, size)
    }

    override func getAxRect(_ cm: CancellationMode) async throws -> Rect? {
        try await macApp.getAxRect(windowId, cm)
    }

    /// The rect from the window server, which doesn't wait for the app: an app can be slow to answer, e.g. while its window
    /// is resized. From the app if a frame change is queued for the window: the app answers after it applies it
    @MainActor override func getQuickRect(_ cm: CancellationMode, toKeep: Bool = false) async throws -> Rect? {
        if !macApp.hasPendingFrameChange(windowId), let nativeWindowId = macApp.nativeWindowId(of: windowId),
           let rect = toKeep ? windowServerRectsOfUnscaledWindows([nativeWindowId])[nativeWindowId] : windowServerRect(nativeWindowId)
        {
            return rect
        }
        return try await getAxRect(cm)
    }
}

extension Window {
    /// A second shortcut can reveal the workspace or move the window while this layout waits for a frame.
    @MainActor func canHideInCorner(on workspace: Workspace) -> Bool {
        nodeWorkspace === workspace && !workspace.isVisible && lifeStatus != .dead && !isKeptLive &&
            !(parent is MacosHiddenAppsWindowsContainer) && (scratchpad == nil || app.isPopupKeptOpen)
    }

    @MainActor
    func relayoutWindow(on workspace: Workspace, _ cm: CancellationMode, forceTile: Bool = false) async throws {
        let data = forceTile
            ? unbindAndGetBindingDataForNewTilingWindow(workspace, window: self)
            : try await unbindAndGetBindingDataForNewWindow(self.asMacWindow().windowId, self.asMacWindow().macApp, workspace, window: self, cm)
        bind(to: data.parent, adaptiveWeight: data.adaptiveWeight, index: data.index)
    }
}

// The function is private because it's unsafe. It leaves the window in unbound state
@MainActor
private func unbindAndGetBindingDataForNewWindow(_ windowId: OpaqueWindowId, _ macApp: MacApp, _ workspace: Workspace, window: Window?, _ cm: CancellationMode) async throws -> BindingData {
    let windowLevel = try await macApp.getWindowLevel(windowId, cm)
    return switch try await macApp.getAxUiElementWindowType(windowId, windowLevel, cm) {
        case .popup: BindingData(parent: macosPopupWindowsContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        case .dialog: BindingData(parent: workspace.floatingWindowsContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        case .window: unbindAndGetBindingDataForNewTilingWindow(workspace, window: window)
    }
}

// The function is private because it's unsafe. It leaves the window in unbound state
@MainActor
private func unbindAndGetBindingDataForNewTilingWindow(_ workspace: Workspace, window: Window?) -> BindingData {
    window?.unbindFromParent() // It's important to unbind to get correct data from below
    if let (tilingParent, index) = workspace.mostRecentWindowRecursive?.nearestAliveTilingParent() {
        return BindingData(parent: tilingParent, adaptiveWeight: WEIGHT_AUTO, index: index + 1)
    } else {
        return BindingData(
            parent: workspace.rootTilingContainer,
            adaptiveWeight: WEIGHT_AUTO,
            index: INDEX_BIND_LAST,
        )
    }
}

@MainActor
func runOnWindowDetected(ifConventional window: Window) async {
    switch window.windowParentCases {
        case .tilingContainer, .floatingWindowsContainer, .macosMinimizedWindowsContainer,
             .macosFullscreenWindowsContainer, .macosHiddenAppsWindowsContainer:
            if let scratchpad = window.scratchpad { // Scratchpad apps don't participate in on-window-detected callbacks
                // Exclude `window` itself: a newly detected conventional window starts bound to a tiling container
                // before `runOnWindowDetected` runs
                if let tiledWorkspace = window.app.tiledPopupWindow(excluding: window)?.nodeWorkspace {
                    // App is temporarily tiled: keep the tiled sibling intact and float this extra window beside it
                    window.bindAsFloatingWindow(to: tiledWorkspace)
                    if tiledWorkspace.isVisible { return }
                } else {
                    summonScratchpadWindow(window, scratchpad, to: globalFocus.workspace, frame: .configured)
                }
                if let app = window.app as? MacApp,
                   !app.isPopupKeptOpen,
                   shouldHideDetectedPopup(
                       isStartup: isStartup,
                       isActive: app.nsApp.isActive,
                       wasJustLaunched: isRecentlyLaunchedScratchpadApp(app.rawAppBundleId),
                   ),
                   !app.isAppHidden
                {
                    if isStartup {
                        _ = hidePopupApp(app, reason: "startup")
                    } else {
                        // A foreground launch via Spotlight, Dock or URL handler can create its first window briefly
                        // before macOS marks the app active. Recheck after a short pause before hiding it
                        let logName = window.logDescription
                        Task.startUnstructured { @MainActor in
                            try await Task.sleep(for: .milliseconds(500))
                            guard TrayMenuModel.shared.isEnabled, !app.nsApp.isTerminated, app.isScratchpadApp,
                                  !app.isAppHidden, !app.isPopupKeptOpen,
                                  shouldHideDetectedPopup(
                                      isStartup: false,
                                      isActive: app.nsApp.isActive,
                                      wasJustLaunched: isRecentlyLaunchedScratchpadApp(app.rawAppBundleId),
                                  )
                            else { return }
                            _ = hidePopupApp(app, reason: "opened \(logName) in the background")
                        }
                    }
                }
                return
            }
            let layout = global_layoutForNextDetectedWindow
            global_layoutForNextDetectedWindow = nil
            defer {
                if let layout {
                    await LayoutCommand(args: LayoutCmdArgs(rawArgs: [], toggleBetween: [layout]))
                        .run(.defaultEnv.withWindowId(window.windowId), .emptyStdin)
                }
            }
            if let layout {
                await LayoutCommand(args: LayoutCmdArgs(rawArgs: [], toggleBetween: [layout]))
                    .run(.defaultEnv.withWindowId(window.windowId), .emptyStdin)
            }
            let isTiledByTitleRule = await runWindowDetectedCallbacks(.defaultEnv, CmdIoImpl.emptyStdinIgnoringOut, window).isTiledByTitleRule
            // `layout --for-next-detected-window` is about this window in particular
            if layout == nil {
                await handleExtraWindow(window, isTiledByTitleRule: isTiledByTitleRule)
                // Windows that were open before AeroSpace started keep their place
                if !isStartup { returnToTileOfClosedWindow(window) }
            }
        case .macosPopupWindowsContainer, nil:
            break
    }
}

@MainActor
func onWindowDetected(_ env: CmdEnv, _ io: CmdIo, _ window: Window) async -> Int32ExitCode {
    await runWindowDetectedCallbacks(env, io, window).exitCode
}

@MainActor
private func runWindowDetectedCallbacks(_ env: CmdEnv, _ io: CmdIo, _ window: Window) async -> (exitCode: Int32ExitCode, isTiledByTitleRule: Bool) {
    broadcastEvent(.windowDetected(
        windowId: window.windowId,
        workspace: window.nodeWorkspace?.name,
        appBundleId: window.app.rawAppBundleId,
        appName: window.app.name,
    ))
    var lastExitCode = Int32ExitCode.succ
    var isTiledByTitleRule = false
    for callback in config.onWindowDetected where await callback.matches(window) {
        lastExitCode = await callback.run.run(env.withWindowId(window.windowId), io)
        if callback.tilesByTitle { isTiledByTitleRule = true }
        if !callback.checkFurtherCallbacks {
            return (lastExitCode, isTiledByTitleRule)
        }
    }
    return (lastExitCode, isTiledByTitleRule)
}

extension WindowDetectedCallback {
    @MainActor
    func matches(_ window: Window) async -> Bool {
        switch self.matcher {
            case .legacy(let matcher):
                if let startupMatcher = matcher.duringAeroSpaceStartup, startupMatcher != isStartup {
                    return false
                }
                if let regex = matcher.windowTitleRegexSubstring, (try? await window.getTitle(.nonCancellable))?.contains(caseInsensitiveRegex: regex) != true {
                    return false
                }
                if let appId = matcher.appId, appId != window.app.rawAppBundleId {
                    return false
                }
                if let regex = matcher.appNameRegexSubstring, !(window.app.name ?? "").contains(caseInsensitiveRegex: regex) {
                    return false
                }
                if let workspace = matcher.workspace, workspace != window.nodeWorkspace?.name {
                    return false
                }
                return true
            case .command(let command):
                return await command.run(.defaultEnv.withWindowId(window.windowId), .emptyStdin).exitCode.rawValue == 0
        }
    }
}
