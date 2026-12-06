@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct RefreshTest {
    init() { setUpWorkspacesForTests() }

    @Test func mergeOptimisticPreLayout() {
        assertEquals(OptimisticPreLayout.no.merged(withNewer: .no), .no)
        assertEquals(OptimisticPreLayout.no.merged(withNewer: .yes), .yes)
        assertEquals(OptimisticPreLayout.no.merged(withNewer: .ifFocusedWorkspaceHasWindowOf(1)), .ifFocusedWorkspaceHasWindowOf(1))
        // A refresh that doesn't ask for a pre-layout doesn't take it from the other
        assertEquals(OptimisticPreLayout.yes.merged(withNewer: .no), .yes)
        assertEquals(OptimisticPreLayout.ifFocusedWorkspaceHasWindowOf(1).merged(withNewer: .no), .ifFocusedWorkspaceHasWindowOf(1))
        // The app activated last counts
        assertEquals(
            OptimisticPreLayout.ifFocusedWorkspaceHasWindowOf(1).merged(withNewer: .ifFocusedWorkspaceHasWindowOf(2)),
            .ifFocusedWorkspaceHasWindowOf(2),
        )
        assertEquals(OptimisticPreLayout.ifFocusedWorkspaceHasWindowOf(1).merged(withNewer: .yes), .yes)
        assertEquals(OptimisticPreLayout.yes.merged(withNewer: .ifFocusedWorkspaceHasWindowOf(2)), .yes)
    }

    @Test func heavyRefreshStartsRightAwayWithoutLightSessions() {
        var gate = HeavyRefreshGate()
        assertEquals(describe(gate.schedule(refresh(.hotkeyBinding, .yes))), "hotkeyBinding yes")
        assertEquals(describe(gate.schedule(refresh(.ax("AXMoved"), .no))), "ax(AXMoved) no")
    }

    @Test func heavyRefreshWaitsForTheLightSession() {
        var gate = HeavyRefreshGate()
        gate.lightSessionStarted()
        assertNil(gate.schedule(refresh(.globalObserver("activated"), .ifFocusedWorkspaceHasWindowOf(1))))
        assertNil(gate.schedule(refresh(.ax("AXMoved"), .no)))
        // One refresh for all of them, with the pre-layout that the activation asked for
        assertEquals(describe(gate.lightSessionEnded(trailingRefresh: .hotkeyBinding)), "hotkeyBinding ifFocusedWorkspaceHasWindowOf(1)")
        // Nothing is left over
        assertEquals(describe(gate.schedule(refresh(.ax("AXMoved"), .no))), "ax(AXMoved) no")
    }

    @Test func newerActivationCounts() {
        var gate = HeavyRefreshGate()
        gate.lightSessionStarted()
        assertNil(gate.schedule(refresh(.globalObserver("activated"), .ifFocusedWorkspaceHasWindowOf(1))))
        assertNil(gate.schedule(refresh(.globalObserver("activated"), .ifFocusedWorkspaceHasWindowOf(2))))
        assertEquals(describe(gate.lightSessionEnded(trailingRefresh: .hotkeyBinding)), "hotkeyBinding ifFocusedWorkspaceHasWindowOf(2)")
    }

    @Test func deferredRefreshRunsWithoutTrailingRefresh() {
        // E.g. focus follows the mouse, a window is dragged, or the session was cancelled
        var gate = HeavyRefreshGate()
        gate.lightSessionStarted()
        assertNil(gate.schedule(refresh(.resetManipulatedWithMouse, .yes)))
        assertNil(gate.schedule(refresh(.ax("AXMoved"), .no)))
        assertEquals(describe(gate.lightSessionEnded(trailingRefresh: nil)), "ax(AXMoved) yes")
        assertNil(gate.lightSessionEnded(trailingRefresh: nil))
    }

    @Test func nothingToRunAfterTheLightSession() {
        var gate = HeavyRefreshGate()
        gate.lightSessionStarted()
        assertNil(gate.lightSessionEnded(trailingRefresh: nil))
    }

    @Test func mouseUpKeepsTheRefreshOfTheDragEnd() {
        // The refresh that the end of the drag scheduled lays the windows out right away
        assertEquals(leftMouseUpAction(isDesktopClickOnAnotherMonitor: false, endedDrag: true), .keepDragEndRefresh)
        // E.g. a click on the close button of an unfocused window
        assertEquals(leftMouseUpAction(isDesktopClickOnAnotherMonitor: false, endedDrag: false), .refresh)
        assertEquals(leftMouseUpAction(isDesktopClickOnAnotherMonitor: true, endedDrag: false), .focusClickedMonitor)
        assertEquals(leftMouseUpAction(isDesktopClickOnAnotherMonitor: true, endedDrag: true), .focusClickedMonitor)
    }

    @Test func anotherRefreshWouldReplaceThePreLayoutOfTheDragEnd() {
        // Why the mouse up doesn't schedule one: without a light session, the newer refresh replaces the older one, which
        // hands over only its pre-layout. See: cancelledRefreshHandsItsPreLayoutOver
        var gate = HeavyRefreshGate()
        assertEquals(describe(gate.schedule(refresh(.resetManipulatedWithMouse, .yes))), "resetManipulatedWithMouse yes")
        assertEquals(describe(gate.schedule(refresh(.globalObserverLeftMouseUp, .no))), "globalObserverLeftMouseUp no")
    }

    @Test func cancelledRefreshHandsItsPreLayoutOver() {
        // A notification about the dragged window cancels the refresh of the drag end before it laid the windows out
        var gate = HeavyRefreshGate()
        let dragEnd = gate.schedule(refresh(.resetManipulatedWithMouse, .yes))!
        _ = gate.started(dragEnd)
        let replacement = gate.schedule(refresh(.ax("AXMoved"), .no))!
        assertEquals(describe(replacement), "ax(AXMoved) yes")
        // And the replacement hands it over in turn
        _ = gate.started(replacement)
        assertEquals(describe(gate.schedule(refresh(.ax("AXResized"), .no))), "ax(AXResized) yes")
    }

    @Test func preLayoutThatRanIsNotHandedOver() {
        var gate = HeavyRefreshGate()
        let dragEnd = gate.schedule(refresh(.resetManipulatedWithMouse, .yes))!
        gate.preLayoutDone(gate.started(dragEnd))
        assertEquals(describe(gate.schedule(refresh(.ax("AXMoved"), .no))), "ax(AXMoved) no")
    }

    @Test func refreshWithoutPreLayoutHandsNothingOver() {
        var gate = HeavyRefreshGate()
        _ = gate.started(gate.schedule(refresh(.ax("AXMoved"), .no))!)
        assertEquals(describe(gate.schedule(refresh(.ax("AXResized"), .no))), "ax(AXResized) no")
    }

    @Test func endOfTheReplacedRefreshDoesNotDropThePreLayoutOfTheNewOne() {
        var gate = HeavyRefreshGate()
        let replacedId = gate.started(gate.schedule(refresh(.resetManipulatedWithMouse, .yes))!)
        let replacement = gate.schedule(refresh(.ax("AXMoved"), .no))!
        _ = gate.started(replacement)
        // The replaced one ends once it notices that it's cancelled
        gate.preLayoutDone(replacedId)
        assertEquals(describe(gate.schedule(refresh(.ax("AXResized"), .no))), "ax(AXResized) yes")
    }

    @Test func newerPreLayoutCountsWhenHandedOver() {
        var gate = HeavyRefreshGate()
        _ = gate.started(gate.schedule(refresh(.globalObserver("activated"), .ifFocusedWorkspaceHasWindowOf(1)))!)
        assertEquals(
            describe(gate.schedule(refresh(.globalObserver("activated"), .ifFocusedWorkspaceHasWindowOf(2)))),
            "globalObserver(activated) ifFocusedWorkspaceHasWindowOf(2)",
        )
        _ = gate.started(gate.schedule(refresh(.resetManipulatedWithMouse, .yes))!)
        assertEquals(
            describe(gate.schedule(refresh(.globalObserver("activated"), .ifFocusedWorkspaceHasWindowOf(2)))),
            "globalObserver(activated) yes",
        )
    }

    @Test func lightSessionTakesThePreLayoutOverFromTheRefreshThatItCancels() {
        var gate = HeavyRefreshGate()
        _ = gate.started(gate.schedule(refresh(.resetManipulatedWithMouse, .yes))!)
        gate.lightSessionStarted()
        assertEquals(describe(gate.lightSessionEnded(trailingRefresh: .hotkeyBinding)), "hotkeyBinding yes")
        // Without a trailing refresh, the refresh runs as it was
        var gate2 = HeavyRefreshGate()
        _ = gate2.started(gate2.schedule(refresh(.resetManipulatedWithMouse, .yes))!)
        gate2.lightSessionStarted()
        assertEquals(describe(gate2.lightSessionEnded(trailingRefresh: nil)), "resetManipulatedWithMouse yes")
    }

    @Test func mouseUpWithoutDrag() async throws {
        currentlyManipulatedWithMouseWindowId = nil
        assertFalse(try await resetManipulatedWithMouseIfPossible())
    }

    @Test func overlappingLightSessions() {
        var gate = HeavyRefreshGate()
        gate.lightSessionStarted()
        gate.lightSessionStarted()
        assertNil(gate.schedule(refresh(.globalObserver("activated"), .ifFocusedWorkspaceHasWindowOf(1))))
        // The other session is still running
        assertNil(gate.lightSessionEnded(trailingRefresh: .hotkeyBinding))
        assertEquals(describe(gate.lightSessionEnded(trailingRefresh: nil)), "hotkeyBinding ifFocusedWorkspaceHasWindowOf(1)")
    }

    @Test func nativeFocusOnceTheFocusChanged() {
        let workspace = Workspace.get(byName: name)
        let window1 = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        let window2 = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)

        assertTrue(window2.focusWindow())

        let focus = PendingNativeFocus(focusBefore: window1, focusAfter: window2)
        focus.focusIfPending()
        assertEquals(TestApp.shared.focusedWindow, window2)
        TestApp.shared.focusedWindow = nil
        focus.focusIfPending()
        assertNil(TestApp.shared.focusedWindow)
    }

    @Test func staleSessionDoesNotTakeTheNativeFocusBack() {
        let workspace = Workspace.get(byName: name)
        let window1 = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        let window2 = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)
        let window3 = TestWindow.new(id: 3, parent: workspace.rootTilingContainer)

        // The session focused window2, then another session focused window3 while this one waited for the windows
        let focus = PendingNativeFocus(focusBefore: window1, focusAfter: window2)
        assertTrue(window3.focusWindow())
        focus.focusIfPending()
        assertNil(TestApp.shared.focusedWindow)
        assertNil(focus.window)
    }

    @Test func noNativeFocusIfTheFocusDidNotChange() {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        PendingNativeFocus(focusBefore: window, focusAfter: window).focusIfPending()
        PendingNativeFocus(focusBefore: window, focusAfter: nil).focusIfPending()
        assertNil(TestApp.shared.focusedWindow)
    }

    @Test func hideTheOldWorkspaceBeforeTheFocusMoves() {
        // The focused window is one of the shown windows
        assertEquals(
            layoutStepsAfterShowingWindows(isFocusing: true, isHidingWindows: true),
            [.waitForShownWindows, .hideWindows, .nativeFocus],
        )
        // Nothing to hide: only the focused window is waited for
        assertEquals(
            layoutStepsAfterShowingWindows(isFocusing: true, isHidingWindows: false),
            [.waitForFocusedWindow, .hideWindows, .nativeFocus],
        )
        assertEquals(layoutStepsAfterShowingWindows(isFocusing: false, isHidingWindows: true), [.waitForShownWindows, .hideWindows])
        assertEquals(layoutStepsAfterShowingWindows(isFocusing: false, isHidingWindows: false), [.hideWindows])
    }

    @Test func hidesAreQueuedBeforeTheNativeFocus() {
        for isFocusing in [true, false] {
            for isHidingWindows in [true, false] {
                let steps = layoutStepsAfterShowingWindows(isFocusing: isFocusing, isHidingWindows: isHidingWindows)
                assertEquals(steps.count(where: { $0 == .hideWindows }), 1)
                assertEquals(steps.contains(.nativeFocus), isFocusing)
                if let focus = steps.firstIndex(of: .nativeFocus) {
                    assertTrue(steps.firstIndex(of: .hideWindows)! < focus)
                    assertEquals(steps.last, .nativeFocus)
                }
                // The windows are waited for before the old ones hide, and thus before the focus moves
                let wait = steps.firstIndex { $0 == .waitForShownWindows || $0 == .waitForFocusedWindow }
                if let wait { assertTrue(wait < steps.firstIndex(of: .hideWindows)!) }
            }
        }
    }

    @Test func knownFloatingRectsAreNotAskedFor() async throws {
        let workspace = Workspace.get(byName: name)
        let rect = Rect(topLeftX: 100, topLeftY: 100, width: 400, height: 300)
        let known = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: rect)
        let other = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, rect: rect)

        let shownFromCorner = Rect(topLeftX: 200, topLeftY: 150, width: 400, height: 300)
        try await workspace.layoutWorkspace(knownFloatingRects: [known.windowId: shownFromCorner])
        assertEquals(known.lastObservedFloatingRect?.topLeftX, 200)
        assertEquals(known.lastObservedFloatingRect?.topLeftY, 150)
        assertEquals(other.lastObservedFloatingRect?.topLeftX, 100)
        assertEquals(other.lastObservedFloatingRect?.topLeftY, 100)
    }

    @Test func knownRectsOfWindowsToHide() {
        let slot = Rect(topLeftX: 0, topLeftY: 0, width: 800, height: 600)
        let settled = Rect(topLeftX: 0, topLeftY: 0, width: 900, height: 600)
        // Where the window server had the window once AeroSpace put it there
        assertEquals(knownRectBeforeHide(isFloating: true, settled: settled, slot: nil, minimumWidth: 0, corner: .bottomLeftCorner)?.width, 900)
        assertEquals(knownRectBeforeHide(isFloating: false, settled: settled, slot: slot, minimumWidth: 900, corner: .bottomLeftCorner)?.width, 900)
        // Where the layout put a tiling window
        assertEquals(knownRectBeforeHide(isFloating: false, settled: nil, slot: slot, minimumWidth: 0, corner: .bottomLeftCorner)?.width, 800)
        assertEquals(knownRectBeforeHide(isFloating: false, settled: nil, slot: slot, minimumWidth: 800.5, corner: .bottomLeftCorner)?.width, 800)
        // Wider than its slot: only the bottom left corner depends on the width
        assertNil(knownRectBeforeHide(isFloating: false, settled: nil, slot: slot, minimumWidth: 900, corner: .bottomLeftCorner))
        assertEquals(knownRectBeforeHide(isFloating: false, settled: nil, slot: slot, minimumWidth: 900, corner: .bottomRightCorner)?.width, 800)
        // Unknown
        assertNil(knownRectBeforeHide(isFloating: false, settled: nil, slot: nil, minimumWidth: 0, corner: .bottomRightCorner))
        assertNil(knownRectBeforeHide(isFloating: true, settled: nil, slot: slot, minimumWidth: 0, corner: .bottomRightCorner))
    }

    @Test func rectIntersects() {
        let left = Rect(topLeftX: 0, topLeftY: 0, width: 100, height: 100)
        // Touching edge is not an overlap
        assertFalse(left.intersects(Rect(topLeftX: 100, topLeftY: 0, width: 100, height: 100)))
        assertFalse(left.intersects(Rect(topLeftX: 0, topLeftY: 100, width: 100, height: 100)))
        // Gapped tiles don't overlap
        assertFalse(left.intersects(Rect(topLeftX: 116, topLeftY: 0, width: 100, height: 100)))
        // Accordion / overlapping rects do
        assertTrue(left.intersects(Rect(topLeftX: 50, topLeftY: 0, width: 100, height: 100)))
        assertTrue(left.intersects(Rect(topLeftX: 0, topLeftY: 50, width: 100, height: 100)))
    }

    @Test func overlapsAnyRectChecks() {
        let a = Rect(topLeftX: 14, topLeftY: 41, width: 842, height: 1061)
        let b = Rect(topLeftX: 872, topLeftY: 41, width: 842, height: 1061)
        let acc = Rect(topLeftX: 134, topLeftY: 41, width: 1580, height: 1061)
        assertFalse(overlapsAnyRect(a, others: []))
        assertFalse(overlapsAnyRect(nil, others: []))
        assertFalse(overlapsAnyRect(a, others: [b]))
        assertTrue(overlapsAnyRect(a, others: [acc]))
        assertTrue(overlapsAnyRect(nil, others: [a]))
        assertTrue(overlapsAnyRect(a, others: [b, nil]))
    }

    @Test func shouldRaiseBeforeHideOnlyWhenOverlapping() async throws {
        let ws = Workspace.get(byName: name)
        let w1 = TestWindow.new(id: 1, parent: ws.rootTilingContainer)
        let w2 = TestWindow.new(id: 2, parent: ws.rootTilingContainer)

        // Side-by-side tiles: no overlap -> no pre-hide raise needed
        ws.rootTilingContainer.layout = .tiles
        try await ws.layoutWorkspace()
        assertFalse(shouldRaiseBeforeHide(w1, shownWindows: [w1, w2]))
        assertFalse(shouldRaiseBeforeHide(w2, shownWindows: [w1, w2]))
        assertFalse(shouldRaiseBeforeHide(w1, shownWindows: [w1]))

        // Accordion: overlapping slots -> raise target before hiding outgoing windows
        ws.rootTilingContainer.layout = .accordion
        try await ws.layoutWorkspace()
        assertTrue(shouldRaiseBeforeHide(w1, shownWindows: [w1, w2]))
        assertTrue(shouldRaiseBeforeHide(w2, shownWindows: [w1, w2]))

        // Back to tiles, but w1's minimum size overflows onto w2 -> overlap
        ws.rootTilingContainer.layout = .tiles
        try await ws.layoutWorkspace()
        w1.learnedMinimumSize = CGSize(width: 2000, height: 0)
        assertTrue(shouldRaiseBeforeHide(w2, shownWindows: [w1, w2]))
        w1.learnedMinimumSize = .zero

        // Floating window overlapping tiled window
        let floating = TestWindow.new(id: 3, parent: ws.floatingWindowsContainer, rect: Rect(topLeftX: 50, topLeftY: 50, width: 300, height: 300))
        try await ws.layoutWorkspace()
        assertTrue(shouldRaiseBeforeHide(w1, shownWindows: [w1, w2, floating]))
        assertTrue(shouldRaiseBeforeHide(floating, shownWindows: [w1, w2, floating]))

        // Window on another workspace doesn't count
        let otherWs = Workspace.get(byName: name + "-other")
        let otherWin = TestWindow.new(id: 4, parent: otherWs.rootTilingContainer)
        try await otherWs.layoutWorkspace()
        assertFalse(shouldRaiseBeforeHide(otherWin, shownWindows: [w1, w2, otherWin]))
        assertFalse(shouldRaiseBeforeHide(otherWin, shownWindows: [w1, w2]))
    }
}

private func refresh(_ event: RefreshSessionEvent, _ optimisticPreLayout: OptimisticPreLayout) -> HeavyRefresh {
    HeavyRefresh(event: event, optimisticPreLayout: optimisticPreLayout)
}

private func describe(_ refresh: HeavyRefresh?) -> String? {
    refresh.map { "\($0.event) \($0.optimisticPreLayout)" }
}
