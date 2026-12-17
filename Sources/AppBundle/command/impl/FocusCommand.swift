import AppKit
import Common

struct FocusCommand: Command {
    let args: FocusCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        if let window = target.windowOrNil, await shouldFailBecauseFullscreen_nonCancellable(
            window: window,
            failIfFullscreen: args.failIfFullscreen,
            failIfMacosNativeFullscreen: args.failIfMacosNativeFullscreen,
        ) {
            return .fail
        }
        // todo bug: floating windows break mru
        let floatingWindows = args.floatingAsTiling ? await makeFloatingWindowsSeenAsTiling(workspace: target.workspace) : []
        defer {
            if args.floatingAsTiling {
                restoreFloatingWindows(floatingWindows: floatingWindows, workspace: target.workspace)
            }
        }
        return await _run(target, io)
    }

    @MainActor private func _run(_ target: LiveFocus, _ io: CmdIo) async -> BinaryExitCode {
        switch args.target {
            case .direction(let direction):
                if let window = target.windowOrNil, let windowToFocus = findFocusableNeighbor(from: window, in: direction) {
                    return .from(bool: windowToFocus.focusWindow())
                } else {
                    return hitWorkspaceBoundaries(target, io, args, direction)
                }
            case .windowId(let windowId):
                if let windowToFocus = Window.get(byId: windowId) {
                    let hasParkedTiledPopup = windowToFocus.scratchpad != nil
                        && windowToFocus.parent is MacosHiddenAppsWindowsContainer
                        && (windowToFocus.isTemporarilyTiledPopupInHiddenAppsContainer
                            || windowToFocus.app.tiledPopupWindow != nil)
                    if windowToFocus.scratchpad != nil,
                       !(windowToFocus.parent is MacosMinimizedWindowsContainer),
                       isTiledPopupHiddenForInvisibleWorkspace(pid: windowToFocus.app.pid) || hasParkedTiledPopup
                    {
                        // App was hidden for its invisible tiled workspace (or is mid-reactivation before
                        // syncWindowsOfApp catches up): restore in place without summoning and destroying the tile
                        clearTiledPopupHiddenForInvisibleWorkspace(pid: windowToFocus.app.pid)
                        if windowToFocus.app.isAppHidden {
                            guard windowToFocus.app.unhideApp() else {
                                return .fail(io.err("Failed to unhide window with ID \(windowId)"))
                            }
                        }
                        if !config.automaticallyUnhideMacosHiddenApps {
                            try? await syncWindowsOfApp(pid: windowToFocus.app.pid, isHidden: false)
                        }
                    } else if windowToFocus.isHiddenPopup {
                        if windowToFocus.parent is MacosFullscreenWindowsContainer {
                            guard windowToFocus.app.unhideApp() else {
                                return .fail(io.err("Failed to unhide window with ID \(windowId)"))
                            }
                        } else if let macWindow = windowToFocus as? MacWindow, let scratchpad = windowToFocus.scratchpad {
                            clearSuppressedFallbackAfterPopupHide()
                            guard await showScratchpadWindow(macWindow, scratchpad, to: globalFocus.workspace, activating: true) else {
                                return .fail(io.err("Failed to unhide window with ID \(windowId)"))
                            }
                        } else {
                            return .fail(io.err("Window with ID \(windowId) is hidden"))
                        }
                    }
                    return .from(bool: windowToFocus.focusWindow())
                } else {
                    return .fail(io.err("Can't find window with ID \(windowId)"))
                }
            case .dfsIndex(let dfsIndex):
                let windows = target.workspace.rootTilingContainer.allInhabitedLeafWindowsRecursive.filter { !$0.isHiddenPopup }
                if let windowToFocus = windows.getOrNil(atIndex: Int(dfsIndex)) {
                    return .from(bool: windowToFocus.focusWindow())
                } else {
                    return .fail(io.err("Can't find window with DFS index \(dfsIndex)"))
                }
            case .dfsRelative(let nextPrev):
                let windows = target.workspace.rootTilingContainer.allInhabitedLeafWindowsRecursive.filter { !$0.isHiddenPopup }
                guard let currentIndex = windows.firstIndex(where: { $0 == target.windowOrNil }) else {
                    return .fail
                }
                var targetIndex = switch nextPrev {
                    case .dfsNext: currentIndex + 1
                    case .dfsPrev: currentIndex - 1
                }
                if !(0 ..< windows.count).contains(targetIndex) {
                    switch args.boundariesAction {
                        case .stop: return .succ
                        case .fail: return .fail
                        case .wrapAroundTheWorkspace: targetIndex = (targetIndex + windows.count) % windows.count
                        case .wrapAroundAllMonitors: return .fail(io.err(bugPrompt("Must be discarded by args parser")))
                    }
                }
                return .from(bool: windows[targetIndex].focusWindow())
        }
    }
}

@MainActor private func hitWorkspaceBoundaries(
    _ target: LiveFocus,
    _ io: CmdIo,
    _ args: FocusCmdArgs,
    _ direction: CardinalDirection,
) -> BinaryExitCode {
    switch args.boundaries {
        case .workspace:
            return switch args.boundariesAction {
                case .stop: .succ
                case .fail: .fail
                case .wrapAroundTheWorkspace: wrapAroundTheWorkspace(target, io, direction)
                case .wrapAroundAllMonitors: .fail(io.err("Must be discarded by args parser"))
            }
        case .allMonitorsOuterFrame:
            let currentMonitor = target.workspace.workspaceMonitorInfo
            guard let (monitors, index) = currentMonitor.findRelativeMonitor(inDirection: direction) else {
                return .fail(io.err(bugPrompt("Should never happen. Can't find the current monitor")))
            }

            if let targetMonitor = monitors.getOrNil(atIndex: index) {
                return .from(bool: targetMonitor.visibleWorkspace.focusWorkspace())
            } else {
                guard let wrapped = monitors.get(wrappingIndex: index) else { return .fail(io.err(bugPrompt("\(index) \(monitors)"))) }
                return hitAllMonitorsOuterFrameBoundaries(target, io, args, direction, wrapped)
            }
    }
}

@MainActor private func hitAllMonitorsOuterFrameBoundaries(
    _ target: LiveFocus,
    _ io: CmdIo,
    _ args: FocusCmdArgs,
    _ direction: CardinalDirection,
    _ wrappedMonitor: MonitorInfo,
) -> BinaryExitCode {
    switch args.boundariesAction {
        case .stop:
            return .succ
        case .fail:
            return .fail
        case .wrapAroundTheWorkspace:
            return wrapAroundTheWorkspace(target, io, direction)
        case .wrapAroundAllMonitors:
            wrappedMonitor.visibleWorkspace.findFocusableLeafWindowRecursive(snappedTo: direction.opposite)?.markAsMostRecentChild()
            return .from(bool: wrappedMonitor.visibleWorkspace.focusWorkspace())
    }
}

@MainActor private func wrapAroundTheWorkspace(_ target: LiveFocus, _ io: CmdIo, _ direction: CardinalDirection) -> BinaryExitCode {
    guard let windowToFocus = target.workspace.findFocusableLeafWindowRecursive(snappedTo: direction.opposite) else {
        return .fail(io.err(noWindowIsFocused))
    }
    return .from(bool: windowToFocus.focusWindow())
}

/// Finds the closest focusable (inhabited, non-hidden-popup) leaf window in `direction` from `window`
@MainActor private func findFocusableNeighbor(from window: Window, in direction: CardinalDirection) -> Window? {
    for node in window.parentsWithSelf {
        switch node.parent?.cases {
            case .workspace, nil, .macosMinimizedWindowsContainer,
                 .floatingWindowsContainer,
                 .macosFullscreenWindowsContainer,
                 .macosHiddenAppsWindowsContainer,
                 .monitor,
                 .workspacesContainer,
                 .macosPopupWindowsContainer:
                return nil
            case .tilingContainer(let parent):
                guard parent.orientation == direction.orientation, let ownIndex = node.ownIndex(in: .all) else { continue }
                let candidates = direction.isPositive
                    ? stride(from: ownIndex + 1, to: parent.children.count, by: 1)
                    : stride(from: ownIndex - 1, to: -1, by: -1)
                for index in candidates where parent.children[index].tilingTreeNodeCasesOrDie().isInhabited {
                    if let target = parent.children[index].findFocusableLeafWindowRecursive(snappedTo: direction.opposite) {
                        return target
                    }
                }
        }
    }
    return nil
}

@MainActor private func makeFloatingWindowsSeenAsTiling(workspace: Workspace) async -> [FloatingWindowData] {
    let mruBefore = workspace.mostRecentWindowRecursive
    defer {
        mruBefore?.markAsMostRecentChild()
    }
    let floatingWindowsWithTheirCenters = try? await workspace.floatingWindows
        .filter { !$0.isHiddenPopup }
        .mapConcurrentlyOnMain(.nonCancellable) { @MainActor @Sendable window in
            // todo bug: we shouldn't access ax api here. What if the window was moved but it wasn't committed to ax yet?
            (try? await window.getCenter(.nonCancellable)).map { (window, $0) }
        }
        .filterNotNil()
    guard let floatingWindowsWithTheirCenters else { return [] }

    let floatingWindows: [FloatingWindowData] = floatingWindowsWithTheirCenters
        .filter { $0.0.parent === workspace.floatingWindowsContainer }
        .compactMap { (window, center) -> FloatingWindowData? in
            let tilingParent: TilingContainer
            let index: Int
            if let target = center.coerce(in: workspace.workspaceMonitorInfo.visibleRectPaddedByOuterGaps)?
                .findWindowRecursively(in: workspace.rootTilingContainer, virtual: true, fullscreenCoversAll: false)
            {
                guard let targetCenter = target.lastAppliedLayoutVirtualRect?.center else { return nil }
                guard let _tilingParent = target.parent as? TilingContainer else { return nil }
                tilingParent = _tilingParent
                index = switch tilingParent.layout {
                    case .tiles:
                        center.getProjection(tilingParent.orientation) >= targetCenter.getProjection(tilingParent.orientation)
                            ? target.ownIndex(in: .all).orDie() + 1
                            : target.ownIndex(in: .all).orDie()
                    case .accordion:
                        center.getProjection(tilingParent.orientation) >= targetCenter.getProjection(tilingParent.orientation)
                            ? tilingParent.children.count
                            : 0
                }
            } else {
                index = 0
                tilingParent = workspace.rootTilingContainer
            }

            let data = window.unbindFromParent()
            return FloatingWindowData(
                window: window,
                center: center,
                tilingParent: tilingParent,
                adaptiveWeight: data.adaptiveWeight,
                index: index,
            )
        }
        .sortedBy { $0.center.getProjection($0.tilingParent.orientation) }
        .reversed()

    for floating in floatingWindows { // Make floating windows be seen as tiling
        floating.window.bind(to: floating.tilingParent, adaptiveWeight: 1, index: floating.index)
    }
    return floatingWindows
}

@MainActor private func restoreFloatingWindows(floatingWindows: [FloatingWindowData], workspace: Workspace) {
    let mruBefore = workspace.mostRecentWindowRecursive
    defer {
        mruBefore?.markAsMostRecentChild()
    }
    for floating in floatingWindows {
        floating.window.bind(to: workspace.floatingWindowsContainer, adaptiveWeight: floating.adaptiveWeight, index: INDEX_BIND_LAST)
    }
}

private struct FloatingWindowData {
    let window: Window
    let center: Point

    let tilingParent: TilingContainer
    let adaptiveWeight: CGFloat
    let index: Int
}

extension TreeNode {
    @MainActor func findInhabitedLeafWindowRecursive(snappedTo direction: CardinalDirection) -> Window? {
        switch nodeCases {
            case .workspace(let workspace):
                return workspace.rootTilingContainer.findInhabitedLeafWindowRecursive(snappedTo: direction)
            case .window(let window):
                return window.lifeStatus.isInhabited ? window : nil
            case .tilingContainer(let container):
                if direction.orientation == container.orientation {
                    return (direction.isPositive ? container.inhabitedChildren.last : container.inhabitedChildren.first)?
                        .findInhabitedLeafWindowRecursive(snappedTo: direction)
                } else {
                    return container.mostRecentInhabitedChild?.findInhabitedLeafWindowRecursive(snappedTo: direction)
                }
            case .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer,
                 .macosPopupWindowsContainer, .macosHiddenAppsWindowsContainer,
                 .monitor, .workspacesContainer,
                 .floatingWindowsContainer:
                die("Impossible")
        }
    }

    @MainActor func findFocusableLeafWindowRecursive(snappedTo direction: CardinalDirection) -> Window? {
        switch nodeCases {
            case .workspace(let workspace):
                return workspace.rootTilingContainer.findFocusableLeafWindowRecursive(snappedTo: direction)
            case .window(let window):
                return window.lifeStatus.isInhabited && !window.isHiddenPopup ? window : nil
            case .tilingContainer(let container):
                if direction.orientation == container.orientation {
                    let ordered = direction.isPositive ? Array(container.inhabitedChildren.reversed()) : container.inhabitedChildren
                    return ordered.lazy.compactMap { $0.findFocusableLeafWindowRecursive(snappedTo: direction) }.first
                } else {
                    for child in container._mruChildren where child.tilingTreeNodeCasesOrDie().isInhabited {
                        if let found = child.findFocusableLeafWindowRecursive(snappedTo: direction) { return found }
                    }
                    return nil
                }
            case .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer,
                 .macosPopupWindowsContainer, .macosHiddenAppsWindowsContainer,
                 .monitor, .workspacesContainer,
                 .floatingWindowsContainer:
                die("Impossible")
        }
    }
}
