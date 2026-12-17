import AppKit
import Common

@MainActor
private var moveWithMouseTask: Task<(), any Error>? = nil

func movedObs(_: AXObserver, ax: AXUIElement, notif: CFString, _ refcon: UnsafeMutableRawPointer?) {
    // The subscription tells which window it is. Asking the app takes a while
    let nativeWindowId = unsafe axRefconToNativeWindowId(refcon) ?? ax.containingNativeWindowId()
    let notif = notif as String
    let pid = ax.pid
    Task.startUnstructured { @MainActor in
        guard let token: RunSessionGuard = .isServerEnabled else { return }
        let window: Window? = if let nativeWindowId, let pid { Window.get(byNativeId: nativeWindowId, pid: pid) } else { nil }
        guard let window = try await onWindowFrameChanged(window, notif: notif) else { return }
        moveWithMouseTask?.cancel()
        moveWithMouseTask = Task.startUnstructured {
            try checkCancellation(.cancellable)
            try await runLightSession(.ax(notif), token) {
                try await moveWithMouse(window)
            }
        }
    }
}

@MainActor
private func moveWithMouse(_ window: Window) async throws { // todo cover with tests
    resetClosedWindowsCache()
    switch window.windowParentCases {
        case .floatingWindowsContainer:
            try await moveFloatingWindow(window)
        case .macosFullscreenWindowsContainer, .macosMinimizedWindowsContainer, .macosPopupWindowsContainer, .macosHiddenAppsWindowsContainer:
            return // Unconventional windows can't be moved with mouse
        case .tilingContainer:
            // Dragging the left or top edge moves the window as well as resizing it. That's a resize: see resizeWithMouse
            if isGrabbedByEdge(window) {
                // Otherwise, the layout after this event would put the window back where it was
                if isLeftMouseButtonDown { currentlyManipulatedWithMouseWindowId = window.windowId }
                return
            }
            moveTilingWindow(window)
        case nil: return
    }
}

/// The mouse went down on an edge of the window, rather than in it. Told by the event tap, from where the drag started:
/// the cursor goes ahead of an edge that the app is slow to move
@MainActor
private func isGrabbedByEdge(_ window: Window) -> Bool {
    guard let window = window as? MacWindow, let nativeWindowId = window.macApp.nativeWindowId(of: window.windowId) else { return false }
    return nativeWindowId == windowGrabbedByEdge()
}

@MainActor
private func moveFloatingWindow(_ window: Window) async throws {
    // Known to be dragged: the app isn't asked about the focus for every step. See: resizeWithMouse
    if isLeftMouseButtonDown { currentlyManipulatedWithMouseWindowId = window.windowId }
    guard let targetWorkspace = try await window.getQuickRect(.cancellable)?.center.monitorApproximation.visibleWorkspace else { return }
    moveFloatingWindow(window, to: targetWorkspace)
}

@MainActor
func moveFloatingWindow(_ window: Window, to targetWorkspace: Workspace) {
    guard targetWorkspace != window.nodeWorkspace else { return }
    let wasFocused = globalFocus.windowOrNil == window
    if let scratchpad = window.scratchpad {
        moveSiblingScratchpadWindows(
            of: window,
            scratchpad,
            to: targetWorkspace,
            reposition: true,
            keepSticky: window.isSticky,
            preserveTiledSiblings: true,
        )
    }
    window.bindAsFloatingWindow(to: targetWorkspace)
    if wasFocused {
        _ = window.focusWindow()
    }
}

@MainActor
private func moveTilingWindow(_ window: Window) {
    // The mouse button went up meanwhile. currentlyManipulatedWithMouseWindowId would stay set otherwise
    guard isLeftMouseButtonDown else { return }
    currentlyManipulatedWithMouseWindowId = window.windowId
    window.lastAppliedLayoutPhysicalRect = nil
    let mouseLocation = mouseLocation
    let targetWorkspace = mouseLocation.monitorApproximation.visibleWorkspace
    moveTilingWindow(window, mouseLocation: mouseLocation, to: targetWorkspace)
}

@MainActor
func moveTilingWindow(_ window: Window, mouseLocation: Point, to targetWorkspace: Workspace) {
    if targetWorkspace != window.nodeWorkspace { // Move window to a different monitor
        let wasFocused = globalFocus.windowOrNil == window
        // Move scratchpad siblings before hit-testing and computing the insertion index so sibling changes on
        // `targetWorkspace` don't invalidate the slot index
        if let scratchpad = window.scratchpad {
            moveSiblingScratchpadWindows(
                of: window,
                scratchpad,
                to: targetWorkspace,
                reposition: true,
                preserveTiledSiblings: true,
            )
        }
        let swapTarget = mouseLocation
            .findWindowRecursively(in: targetWorkspace.rootTilingContainer, virtual: false, fullscreenCoversAll: false)?
            .takeIf { $0 != window }
        let parent: TilingContainer
        let index: Int
        if let swapTarget,
           let (_parent, _index) = swapTarget.nearestAliveTilingParent(),
           let targetRect = swapTarget.lastAppliedLayoutPhysicalRect
        {
            parent = _parent
            index = mouseLocation.getProjection(_parent.orientation) >= targetRect.center.getProjection(_parent.orientation)
                ? _index + 1
                : _index
        } else {
            parent = targetWorkspace.rootTilingContainer
            index = 0
        }
        window.bind(to: parent, adaptiveWeight: WEIGHT_AUTO, index: index)
        if wasFocused && window.scratchpad != nil {
            _ = window.focusWindow()
        }
    } else if let swapTarget = mouseLocation
        .findWindowRecursively(in: targetWorkspace.rootTilingContainer, virtual: false, fullscreenCoversAll: false)?
        .takeIf({ $0 != window })
    {
        swapWindows(mruDominant: window, swapTarget)
    }
}

@MainActor
func swapWindows(mruDominant window1: Window, _ window2: Window) {
    if window1 == window2 { return }

    let binding2 = window2.unbindFromParent()
    let binding1 = window1.unbindFromParent()

    window2.bind(to: binding1.parent, adaptiveWeight: binding1.adaptiveWeight, index: binding1.index)
    window1.bind(to: binding2.parent, adaptiveWeight: binding2.adaptiveWeight, index: binding2.index)
}

extension Point {
    @MainActor
    func findWindowRecursively(
        in tree: TilingContainer,
        virtual: Bool,
        fullscreenCoversAll: Bool,
        skipHiddenPopups: Bool = false,
    ) -> Window? {
        if fullscreenCoversAll {
            let mru = skipHiddenPopups ? tree.mostRecentNonHiddenPopupWindowRecursive : tree.mostRecentWindowRecursive
            if let window = mru, window.isFullscreen {
                return window
            }
        }
        return _findWindowRecursively(in: tree, virtual: virtual, skipHiddenPopups: skipHiddenPopups)
    }

    @MainActor
    private func _findWindowRecursively(in tree: TilingContainer, virtual: Bool, skipHiddenPopups: Bool) -> Window? {
        let point = self
        func resolve(_ child: TreeNode) -> Window? {
            switch child.tilingTreeNodeCasesOrDie() {
                case .window(let window):
                    return skipHiddenPopups && window.isHiddenPopup ? nil : window
                case .tilingContainer(let container):
                    return _findWindowRecursively(in: container, virtual: virtual, skipHiddenPopups: skipHiddenPopups)
            }
        }
        switch tree.layout {
            case .tiles:
                for child in tree.inhabitedChildren {
                    guard (virtual ? child.lastAppliedLayoutVirtualRect : child.lastAppliedLayoutPhysicalRect)?.contains(point) == true else { continue }
                    if let found = resolve(child) { return found }
                }
                return nil
            case .accordion:
                if skipHiddenPopups {
                    for child in tree._mruChildren where child.tilingTreeNodeCasesOrDie().isInhabited {
                        if let found = resolve(child) { return found }
                    }
                    return nil
                } else {
                    return tree.mostRecentInhabitedChild.flatMap(resolve)
                }
        }
    }
}
