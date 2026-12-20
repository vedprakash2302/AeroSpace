import AppKit
import Common

extension Workspace {
    /// `knownFloatingRects`: the frames of floating windows that are known without asking their apps, e.g. of the ones that
    /// are shown from the corner
    @MainActor
    func layoutWorkspace(knownFloatingRects: [OpaqueWindowId: Rect] = [:]) async throws { // todo revisit API
        if isEffectivelyEmpty { return }
        let rect = workspaceMonitorInfo.visibleRectPaddedByOuterGaps
        // If monitors are aligned vertically and the monitor below has smaller width, then macOS may not allow the
        // window on the upper monitor to take full width. rect.height - 1 resolves this problem
        // But I also faced this problem in monitors horizontal configuration. ¯\_(ツ)_/¯
        try await layoutRecursive(rect.topLeftCorner, width: rect.width, height: rect.height - 1, virtual: rect, LayoutContext(self, knownFloatingRects: knownFloatingRects))
    }
}

extension TreeNode {
    @MainActor
    fileprivate func layoutRecursive(_ point: Point, width: CGFloat, height: CGFloat, virtual: Rect, _ context: LayoutContext) async throws {
        let physicalRect = Rect(topLeftX: point.x, topLeftY: point.y, width: width, height: height)
        switch nodeCases {
            case .monitor(let it):
                try await it.getWorkspacesContainerOrCreate().getVisibleWorkspaceOrCreate(parent: it)
                    .layoutRecursive(point, width: width, height: height, virtual: virtual, context)
            case .workspacesContainer: die()
            case .workspace(let workspace):
                lastAppliedLayoutPhysicalRect = physicalRect
                lastAppliedLayoutVirtualRect = virtual
                try await workspace.rootTilingContainer.layoutRecursive(point, width: width, height: height, virtual: virtual, context)
                try await workspace.floatingWindowsContainer.layoutRecursive(point, width: width, height: height, virtual: virtual, context)
            case .floatingWindowsContainer(let container):
                let allWindows = container.children.filterIsInstance(of: Window.self)
                // Hidden pop-ups stay attached to their last workspace container when
                // `automatically-unhide-macos-hidden-apps = true`, but aren't on screen. Skipping them avoids asking
                // stalled hidden pop-up apps for their frames during visible layout and mouse resizes.
                for window in allWindows where window.isHiddenPopup {
                    window.lastAppliedLayoutPhysicalRect = nil
                    window.lastAppliedLayoutVirtualRect = nil
                }
                let windows = allWindows.filter { !$0.isHiddenPopup }
                if windows.isEmpty { return }
                // todo make it parallel among different workspaces. Get rid of 'try await'
                let cm = CancellationMode.cancellable
                let prefetchedRects = try await prefetchFloatingRects(windows, known: context.knownFloatingRects, cm)
                let knownRects = context.knownFloatingRects.merging(prefetchedRects) { known, _ in known }
                // Without a suspension when every frame is known: the windows that were just asked to move are waited for
                // right after the layout
                let rects: [Rect?] = if windows.allSatisfy({ knownRects[$0.windowId] != nil }) {
                    windows.map { knownRects[$0.windowId] }
                } else {
                    try await windows.mapConcurrentlyOnMain(cm) { window -> Rect? in
                        // A window that was just asked to move would make getQuickRect wait for its app
                        if let rect = knownRects[window.windowId] { return rect }
                        return try await window.getQuickRect(cm, toKeep: true) // Probably not idempotent
                    }
                }
                for (window, windowRect) in zip(windows, rects) {
                    window.lastAppliedLayoutPhysicalRect = nil
                    window.lastAppliedLayoutVirtualRect = nil
                    window.layoutFloatingWindow(context, windowRect)
                }
            case .window(let window):
                if window.windowId != currentlyManipulatedWithMouseWindowId {
                    lastAppliedLayoutVirtualRect = virtual
                    if window.isFullscreen && window == context.workspace.rootTilingContainer.mostRecentWindowRecursive {
                        lastAppliedLayoutPhysicalRect = nil
                        window.layoutFullscreen(context)
                    } else {
                        lastAppliedLayoutPhysicalRect = physicalRect
                        window.isFullscreen = false
                        window.setAxFrame(point, CGSize(width: width, height: height))
                    }
                }
            case .tilingContainer(let container):
                lastAppliedLayoutPhysicalRect = physicalRect
                lastAppliedLayoutVirtualRect = virtual
                switch container.layout {
                    case .tiles:
                        try await container.layoutTiles(point, width: width, height: height, virtual: virtual, context)
                    case .accordion:
                        try await container.layoutAccordion(point, width: width, height: height, virtual: virtual, context)
                }
            case .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer,
                 .macosPopupWindowsContainer, .macosHiddenAppsWindowsContainer:
                return // Nothing to do for weirdos
        }
    }
}

private struct LayoutContext {
    let workspace: Workspace
    let resolvedGaps: ResolvedGaps
    let knownFloatingRects: [OpaqueWindowId: Rect]

    @MainActor
    init(_ workspace: Workspace, knownFloatingRects: [OpaqueWindowId: Rect]) {
        self.workspace = workspace
        self.resolvedGaps = ResolvedGaps(gaps: config.gaps, monitor: workspace.workspaceMonitorInfo)
        self.knownFloatingRects = knownFloatingRects
    }
}

extension Window {
    @MainActor
    fileprivate func layoutFloatingWindow(_ context: LayoutContext, _ windowRect: Rect?) {
        let workspace = context.workspace
        let currentMonitor = windowRect?.center.monitorApproximation
        lastObservedFloatingRect = windowRect
        if let currentMonitor, let windowRect, workspace != currentMonitor.visibleWorkspace {
            let windowTopLeftCorner = windowRect.topLeftCorner
            let xProportion = (windowTopLeftCorner.x - currentMonitor.visibleRect.topLeftX) / currentMonitor.visibleRect.width
            let yProportion = (windowTopLeftCorner.y - currentMonitor.visibleRect.topLeftY) / currentMonitor.visibleRect.height

            let workspaceRect = workspace.workspaceMonitorInfo.visibleRect
            var newX = workspaceRect.topLeftX + xProportion * workspaceRect.width
            var newY = workspaceRect.topLeftY + yProportion * workspaceRect.height

            let windowWidth = windowRect.width
            let windowHeight = windowRect.height
            newX = newX.coerce(in: workspaceRect.minX ... max(workspaceRect.minX, workspaceRect.maxX - windowWidth))
            newY = newY.coerce(in: workspaceRect.minY ... max(workspaceRect.minY, workspaceRect.maxY - windowHeight))

            setAxFrame(Point(x: newX, y: newY), nil)
            lastObservedFloatingRect = Rect(topLeftX: newX, topLeftY: newY, width: windowWidth, height: windowHeight)
            eventLog("\(logDescription) was on another display at \(windowRect.logDescription), moved to workspace \(workspace.name)'s at \(lastObservedFloatingRect?.logDescription ?? "")")
        }
        if isFullscreen {
            layoutFullscreen(context)
            isFullscreen = false
            lastObservedFloatingRect = nil
        }
    }

    @MainActor
    fileprivate func layoutFullscreen(_ context: LayoutContext) {
        let monitorRect = noOuterGapsInFullscreen
            ? context.workspace.workspaceMonitorInfo.visibleRect
            : context.workspace.workspaceMonitorInfo.visibleRectPaddedByOuterGaps
        setAxFrame(monitorRect.topLeftCorner, CGSize(width: monitorRect.width, height: monitorRect.height))
    }
}

extension TilingContainer {
    @MainActor
    fileprivate func layoutTiles(_ point: Point, width: CGFloat, height: CGFloat, virtual: Rect, _ context: LayoutContext) async throws {
        var point = point
        var virtualPoint = virtual.topLeftCorner

        let inhabitedChildren = inhabitedChildren

        guard let delta = ((orientation == .h ? width : height) - CGFloat(inhabitedChildren.sumOfDouble { $0.getWeight(orientation) }))
            .div(inhabitedChildren.count) else { return }

        let lastIndex = inhabitedChildren.indices.last
        let rawGap = context.resolvedGaps.inner.get(orientation).toDouble()
        // Gaps. Consider 4 cases:
        // 1. Multiple children. Layout first child
        // 2. Multiple children. Layout last child
        // 3. Multiple children. Layout child in the middle
        // 4. Single child   let rawGap = gaps.inner.get(orientation).toDouble()
        func gap(_ i: Int) -> CGFloat { rawGap - (i == 0 ? rawGap / 2 : 0) - (i == lastIndex ? rawGap / 2 : 0) }
        for child in inhabitedChildren {
            child.setWeight(orientation, child.getWeight(orientation) + delta)
        }
        // Windows that can't be smaller get their minimum size for this layout. The weights stay, so the split comes back
        // when there's enough space
        let sizes = fitMinimumSizes(
            inhabitedChildren.map { $0.getWeight(orientation) },
            minimums: inhabitedChildren.enumerated().map { i, child in
                let minimum = child.minimumSize(orientation, innerGap: rawGap)
                return minimum > 0 ? minimum + gap(i) : 0
            },
        )
        for (i, child) in inhabitedChildren.enumerated() {
            let size = sizes[i]
            try await child.layoutRecursive(
                i == 0 ? point : point.addingOffset(orientation, rawGap / 2),
                width: orientation == .h ? size - gap(i) : width,
                height: orientation == .v ? size - gap(i) : height,
                virtual: Rect(
                    topLeftX: virtualPoint.x,
                    topLeftY: virtualPoint.y,
                    width: orientation == .h ? size : width,
                    height: orientation == .v ? size : height,
                ),
                context,
            )
            virtualPoint = orientation == .h ? virtualPoint.addingXOffset(size) : virtualPoint.addingYOffset(size)
            point = orientation == .h ? point.addingXOffset(size) : point.addingYOffset(size)
        }
    }

    @MainActor
    fileprivate func layoutAccordion(_ point: Point, width: CGFloat, height: CGFloat, virtual: Rect, _ context: LayoutContext) async throws {
        let inhabitedChildren = inhabitedChildren

        guard let mruIndex: Int = mostRecentInhabitedChild?.ownIndex(in: .inhabitedOnly) else { return }
        for (index, child) in inhabitedChildren.enumerated() {
            let padding = CGFloat(config.accordionPadding)
            let (lPadding, rPadding): (CGFloat, CGFloat) = switch index {
                case 0 where inhabitedChildren.count == 1: (0, 0)
                case 0:                                    (0, padding)
                case inhabitedChildren.indices.last:       (padding, 0)
                case mruIndex - 1:                         (0, 2 * padding)
                case mruIndex + 1:                         (2 * padding, 0)
                default:                                   (padding, padding)
            }
            switch orientation {
                case .h:
                    try await child.layoutRecursive(
                        point + Point(x: lPadding, y: 0),
                        width: width - rPadding - lPadding,
                        height: height,
                        virtual: virtual,
                        context,
                    )
                case .v:
                    try await child.layoutRecursive(
                        point + Point(x: 0, y: lPadding),
                        width: width,
                        height: height - lPadding - rPadding,
                        virtual: virtual,
                        context,
                    )
            }
        }
    }
}

/// The frames that getQuickRect would get from the window server for the floating windows, all in one request, which the
/// main actor doesn't wait for. The windows that it would ask their apps about are left out
@MainActor
private func prefetchFloatingRects(_ windows: [Window], known: [OpaqueWindowId: Rect], _ cm: CancellationMode) async throws -> [OpaqueWindowId: Rect] {
    let toAsk: [(windowId: OpaqueWindowId, nativeWindowId: UInt32)] = windows.compactMap { window in
        guard known[window.windowId] == nil, let window = window as? MacWindow,
              !window.macApp.hasPendingFrameChange(window.windowId),
              let nativeWindowId = window.macApp.nativeWindowId(of: window.windowId)
        else { return nil }
        return (window.windowId, nativeWindowId)
    }
    if toAsk.isEmpty { return [:] }
    // The frames are kept, e.g. for the desk to restore
    let rects = try await fetchWindowServerRectsAsync(toAsk.map(\.nativeWindowId), cm, fetch: windowServerRectsOfUnscaledWindows)
    try checkCancellation(cm)
    var result: [OpaqueWindowId: Rect] = [:]
    for (windowId, nativeWindowId) in toAsk {
        if let rect = rects[nativeWindowId] { result[windowId] = rect }
    }
    return result
}
