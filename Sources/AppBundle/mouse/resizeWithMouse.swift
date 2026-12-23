import AppKit
import Common

@MainActor
private var resizeWithMouseTask: Task<(), any Error>? = nil

func resizedObs(_: AXObserver, ax: AXUIElement, notif: CFString, _ refcon: UnsafeMutableRawPointer?) {
    let notif = notif as String
    // The subscription tells which window it is. Asking the app takes a while
    let nativeWindowId = unsafe axRefconToNativeWindowId(refcon) ?? ax.containingNativeWindowId()
    let pid = ax.pid
    Task.startUnstructured { @MainActor in
        guard let token: RunSessionGuard = .isServerEnabled else { return }
        let window: Window? = if let nativeWindowId, let pid { Window.get(byNativeId: nativeWindowId, pid: pid) } else { nil }
        if let window { onWindowResizeNotification(window) }
        guard let window = try await onWindowFrameChanged(window, notif: notif) else { return }
        resizeWithMouseTask?.cancel()
        resizeWithMouseTask = Task.startUnstructured {
            try checkCancellation(.cancellable)
            try await runLightSession(.ax(notif), token) {
                try await resizeWithMouse(window)
            }
        }
    }
}

/// Returns true if a drag ended, and a refresh that lays the windows out right away was scheduled for it
@MainActor
@discardableResult
func resetManipulatedWithMouseIfPossible(onlyIfPriorToPressGeneration activePressGeneration: UInt64? = nil) async throws -> Bool {
    if let activePressGeneration, manipulatedWithMousePressGeneration == activePressGeneration {
        return false
    }
    stopLimitingResizeWithMouse()
    guard currentlyManipulatedWithMouseWindowId != nil else { return false }
    clearManipulatedWithMouse()
    for workspace in Workspace.all {
        workspace.resetResizeWeightBeforeResizeRecursive()
    }
    scheduleCancellableCompleteRefreshSession(.resetManipulatedWithMouse, optimisticallyPreLayoutWorkspaces: .yes)
    return true
}

private let adaptiveWeightBeforeResizeWithMouseKey = TreeNodeUserDataKey<CGFloat>(key: "adaptiveWeightBeforeResizeWithMouseKey")

@MainActor
private func resizeWithMouse(_ window: Window) async throws { // todo cover with tests
    resetClosedWindowsCache()
    switch window.windowParentCases {
        case nil: return
        case .floatingWindowsContainer:
            // Nothing to do. Known to be dragged, the app isn't asked about the focus for every step of the resize: e.g.
            // WhatsApp is slow to answer while its window is resized, and resizes in jumps meanwhile
            if isLeftMouseButtonDown { markManipulatedWithMouse(window.windowId) }
        case .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer, .macosPopupWindowsContainer, .macosHiddenAppsWindowsContainer:
            return // Nothing to do for unconventional windows
        case .tilingContainer:
            // The mouse button went up meanwhile. currentlyManipulatedWithMouseWindowId would stay set otherwise
            let pressGen = currentMousePressGeneration()
            guard isLeftMouseButtonDown, let rect = try await window.getQuickRect(.cancellable) else { return }
            // Revalidate after suspension so a mouse-up that happened during `getQuickRect` cannot be overwritten.
            guard isLeftMouseButtonDown, currentMousePressGeneration() == pressGen else { return }
            guard let lastAppliedLayoutRect = window.lastAppliedLayoutPhysicalRect else { return }
            // Only the dragged window's minimum can go down, to the size the app shows. Windows that shrink because it grows
            // keep theirs, so that they stay on the screen
            window.lowerLearnedMinimumSize(toAtMost: rect.size)
            limitResizeWithMouse(window, start: lastAppliedLayoutRect, current: rect)
            let (lParent, lOwnIndex, _) = window.closestParent(hasInhabitedChildrenInDirection: .left, withLayout: .tiles) ?? (nil, nil, nil)
            let (dParent, dOwnIndex, _) = window.closestParent(hasInhabitedChildrenInDirection: .down, withLayout: .tiles) ?? (nil, nil, nil)
            let (uParent, uOwnIndex, _) = window.closestParent(hasInhabitedChildrenInDirection: .up, withLayout: .tiles) ?? (nil, nil, nil)
            let (rParent, rOwnIndex, _) = window.closestParent(hasInhabitedChildrenInDirection: .right, withLayout: .tiles) ?? (nil, nil, nil)
            let table: [(CGFloat, TilingContainer?, Int?, Int?)] = [
                (lastAppliedLayoutRect.minX - rect.minX, lParent, 0,                        lOwnIndex),               // Horizontal, to the left of the window
                (rect.maxY - lastAppliedLayoutRect.maxY, dParent, dOwnIndex.map { $0 + 1 }, dParent?.children.count), // Vertical, to the down of the window
                (lastAppliedLayoutRect.minY - rect.minY, uParent, 0,                        uOwnIndex),               // Vertical, to the up of the window
                (rect.maxX - lastAppliedLayoutRect.maxX, rParent, rOwnIndex.map { $0 + 1 }, rParent?.children.count), // Horizontal, to the right of the window
            ]
            for (diff, parent, startIndex, untilIndex) in table {
                if let parent, let startIndex, let untilIndex, untilIndex - startIndex > 0 && abs(diff) > 5 { // 5 pixels should be enough to fight with accumulated floating precision error
                    let orientation = parent.orientation

                    window.parentsWithSelf.lazy
                        .prefix(while: { $0 != parent })
                        .filter {
                            let parent = $0.parent as? TilingContainer
                            return parent?.orientation == orientation && parent?.layout == .tiles
                        }
                        .forEach { $0.setWeight(orientation, $0.getWeightBeforeResize(orientation) + diff) }
                    let inhabitedSiblings = (parent.children.slice(startIndex ..< untilIndex) ?? [])
                        .filter { $0.tilingTreeNodeCasesOrDie().isInhabited }
                    guard let siblingDiff = diff.div(inhabitedSiblings.count) else { return }
                    for sibling in inhabitedSiblings {
                        sibling.setWeight(orientation, sibling.getWeightBeforeResize(orientation) - siblingDiff)
                    }
                }
            }
            markManipulatedWithMouse(window.windowId, pressGeneration: pressGen)
    }
}

extension TreeNode {
    @MainActor
    fileprivate func getWeightBeforeResize(_ orientation: Orientation) -> CGFloat {
        let currentWeight = getWeight(orientation) // Check assertions
        return getUserData(key: adaptiveWeightBeforeResizeWithMouseKey)
            ?? (lastAppliedLayoutVirtualRect?.getDimension(orientation) ?? currentWeight)
            .also { putUserData(key: adaptiveWeightBeforeResizeWithMouseKey, data: $0) }
    }

    fileprivate func resetResizeWeightBeforeResizeRecursive() {
        cleanUserData(key: adaptiveWeightBeforeResizeWithMouseKey)
        for child in children {
            child.resetResizeWeightBeforeResizeRecursive()
        }
    }
}
