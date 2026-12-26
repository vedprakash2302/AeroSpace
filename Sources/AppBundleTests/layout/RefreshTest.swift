@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct RefreshTest {
    init() { setUpWorkspacesForTests() }

    @Test func logsOnlySlowShortcutsAndSeparatesFocusFromCommandTime() throws {
        let start = ContinuousClock.now
        func report(_ ms: Int, kind: CmdKind? = .resize) -> String? {
            slowShortcutMessage(
                started: start, commandStarted: start + .milliseconds(10), commandEnded: start + .milliseconds(25),
                layoutEnded: start + .milliseconds(90), finished: start + .milliseconds(ms), kind: kind,
            )
        }
        #expect(report(99) == nil)
        let log = try #require(report(100))
        #expect(log.contains("focus query and setup: 10"))
        #expect(log.contains("command: 15"))
        #expect(log.contains("layout and activation: 65"))
        #expect(log.contains("tray and border: 10"))
        #expect(log.contains("kind: resize"))
        #expect(report(100, kind: nil)?.contains("kind: compound") == true)
    }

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

    @Test func staleLayoutCannotParkAWindowAfterAWorkspaceSwitch() {
        let first = Workspace.get(byName: "a")
        let second = Workspace.get(byName: "b")
        let third = Workspace.get(byName: "c")
        let window = TestWindow.new(id: 1, parent: first.floatingWindowsContainer)
        _ = second.focusWorkspace()
        #expect(window.canHideInCorner(on: first))
        // A delayed frame read returns after we have already switched back.
        _ = first.focusWorkspace()
        #expect(!window.canHideInCorner(on: first))
        // Even when both workspaces are hidden, the old one cannot decide where to park it.
        _ = second.focusWorkspace()
        window.bindAsFloatingWindow(to: third)
        #expect(!window.canHideInCorner(on: first))
        #expect(window.canHideInCorner(on: third))
        config.scratchpads["chat"] = Scratchpad(appId: window.app.rawAppBundleId!)
        #expect(!window.canHideInCorner(on: third))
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

    @Test func hiddenPopupIsSkippedByFloatingLayout() async throws {
        config.scratchpads["popup"] = Scratchpad(appId: TestApp.other.rawAppBundleId!)
        TestApp.other.isAppHidden = true
        defer { TestApp.other.isAppHidden = false }

        let ws = Workspace.get(byName: name)
        let visibleRect = Rect(topLeftX: 100, topLeftY: 100, width: 500, height: 400)
        let popupRect = Rect(topLeftX: 200, topLeftY: 200, width: 400, height: 300)
        let visible = TestWindow.new(id: 1, parent: ws.floatingWindowsContainer, rect: visibleRect, app: .shared)
        let hiddenPopup = TestWindow.new(id: 2, parent: ws.floatingWindowsContainer, rect: popupRect, app: .other)

        try await ws.layoutWorkspace()
        assertEquals(visible.getAxRectCallCount, 1)
        assertEquals(visible.lastObservedFloatingRect?.topLeftX, visibleRect.topLeftX)
        assertEquals(visible.lastObservedFloatingRect?.topLeftY, visibleRect.topLeftY)
        // Hidden pop-up must not be queried for its frame during visible layout/resize
        assertEquals(hiddenPopup.getAxRectCallCount, 0)
        assertNil(hiddenPopup.lastAppliedLayoutPhysicalRect)
        assertNil(hiddenPopup.lastAppliedLayoutVirtualRect)

        // Once unhidden, layout queries and tracks it normally
        TestApp.other.isAppHidden = false
        try await ws.layoutWorkspace()
        assertEquals(hiddenPopup.getAxRectCallCount, 1)
        assertEquals(hiddenPopup.lastObservedFloatingRect?.topLeftX, popupRect.topLeftX)
        assertEquals(hiddenPopup.lastObservedFloatingRect?.topLeftY, popupRect.topLeftY)
    }

    @Test func canSkipNativeStateQueryInNormalizeLayoutReasonSkipsOnlyHiddenPopups() {
        config.scratchpads["popup"] = Scratchpad(appId: TestApp.other.rawAppBundleId!)
        defer {
            TestApp.shared.isAppHidden = false
            TestApp.other.isAppHidden = false
        }

        let ws = Workspace.get(byName: name)
        let regular = TestWindow.new(id: 1, parent: ws.floatingWindowsContainer, app: .shared)
        let popup = TestWindow.new(id: 2, parent: ws.floatingWindowsContainer, app: .other)

        // Regular window is never skipped, even if hidden
        TestApp.shared.isAppHidden = true
        assertFalse(canSkipNativeStateQueryInNormalizeLayoutReason(regular))

        // Visible pop-up is not skipped
        TestApp.other.isAppHidden = false
        assertFalse(canSkipNativeStateQueryInNormalizeLayoutReason(popup))

        // Hidden pop-up in floating container is skipped
        TestApp.other.isAppHidden = true
        assertTrue(canSkipNativeStateQueryInNormalizeLayoutReason(popup))

        // Hidden pop-up in hidden-apps container is skipped only while its app is still hidden
        enterMacOsNativeUnconventionalState(window: popup, container: ws.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER)
        assertTrue(canSkipNativeStateQueryInNormalizeLayoutReason(popup))
        TestApp.other.isAppHidden = false
        assertFalse(canSkipNativeStateQueryInNormalizeLayoutReason(popup))

        // Minimized and native-fullscreen pop-ups are never skipped
        TestApp.other.isAppHidden = true
        enterMacOsNativeUnconventionalState(window: popup, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        assertFalse(canSkipNativeStateQueryInNormalizeLayoutReason(popup))
        enterMacOsNativeUnconventionalState(window: popup, container: ws.macOsNativeFullscreenWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER)
        assertFalse(canSkipNativeStateQueryInNormalizeLayoutReason(popup))
    }

    @Test func normalizeLayoutReasonSkipsAxQueryForHiddenPopupAndPreservesTimedOutState() async throws {
        config.scratchpads["popup"] = Scratchpad(appId: TestApp.other.rawAppBundleId!)
        defer {
            TestApp.shared.isAppHidden = false
            TestApp.other.isAppHidden = false
        }

        let ws = Workspace.get(byName: name)
        let regular = TestWindow.new(id: 1, parent: ws.floatingWindowsContainer, app: .shared)
        let popup = TestWindow.new(id: 2, parent: ws.floatingWindowsContainer, app: .other)

        // With automatically-unhide-macos-hidden-apps = true, hidden pop-up stays floating with 0 native-state AX queries
        config.automaticallyUnhideMacosHiddenApps = true
        TestApp.other.isAppHidden = true
        try await normalizeLayoutReason()
        assertEquals(regular.getMacosWindowNativeStateCallCount, 1)
        assertEquals(popup.getMacosWindowNativeStateCallCount, 0)
        assertTrue(popup.parent is FloatingWindowsContainer)

        // With automatically-unhide-macos-hidden-apps = false, hidden pop-up still transitions into the hidden-apps
        // container without any native-state AX query, and exits once unhidden
        config.automaticallyUnhideMacosHiddenApps = false
        try await normalizeLayoutReason()
        assertEquals(popup.getMacosWindowNativeStateCallCount, 0)
        assertTrue(popup.parent is MacosHiddenAppsWindowsContainer)

        TestApp.other.isAppHidden = false
        try await normalizeLayoutReason()
        assertEquals(popup.getMacosWindowNativeStateCallCount, 1)
        assertTrue(popup.parent is FloatingWindowsContainer)

        // A timed-out native-state query (nil) preserves a minimized window's minimized container
        enterMacOsNativeUnconventionalState(window: regular, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        regular.nativeStateQueryReturnsNilForTest = true
        try await normalizeLayoutReason()
        assertTrue(regular.parent is MacosMinimizedWindowsContainer)
    }

    @Test func lightSessionFocusQueryTimeoutUsesLongerTimeoutWhenAppChanged() {
        assertEquals(lightSessionFocusQueryTimeout(frontmostPid: 100, currentFocusedPid: 100), .milliseconds(25))
        assertEquals(lightSessionFocusQueryTimeout(frontmostPid: 200, currentFocusedPid: 100), .milliseconds(120))
        assertEquals(lightSessionFocusQueryTimeout(frontmostPid: 200, currentFocusedPid: nil), .milliseconds(120))
        assertEquals(lightSessionFocusQueryTimeout(frontmostPid: nil, currentFocusedPid: 100), .milliseconds(25))
    }

    @Test func awaitWithTimeoutReturnsFastResultPreservesNilBoxAndCancelsSlowFetch() async throws {
        // Fast value succeeds
        let fast = try await awaitWithTimeout(timeout: .milliseconds(200)) { 42 }
        assertEquals(fast, 42)

        // Fast `MainActorRef<Window?>(nil)` is distinguished from a timeout `nil`
        let resolvedNil = try await awaitWithTimeout(timeout: .milliseconds(200)) { MainActorRef<Window?>(nil) }
        assertNotNil(resolvedNil)
        assertNil(resolvedNil?.value)

        // Slow fetch times out promptly without waiting for its full duration
        let start = ContinuousClock.now
        let timedOut: Int? = try await awaitWithTimeout(timeout: .milliseconds(30)) {
            try await Task.sleep(for: .seconds(5))
            return 99
        }
        assertNil(timedOut)
        assertTrue(ContinuousClock.now - start < .seconds(1))

        // Fetch that completes right as the timeout fires (ignores cancellation on its final step) is not discarded
        let boundary: Int? = try await awaitWithTimeout(timeout: .milliseconds(15)) {
            try? await Task.sleep(for: .milliseconds(25))
            return 7
        }
        assertEquals(boundary, 7)
    }

    @Test func selectTopmostManagedWindowSkipsPopupsMinimizedAndHiddenWindows() {
        config.scratchpads["popup"] = Scratchpad(appId: TestApp.other.rawAppBundleId!)
        TestApp.other.isAppHidden = true
        defer { TestApp.other.isAppHidden = false }

        let ws = Workspace.get(byName: name)
        let popup = TestWindow.new(id: 1, parent: macosPopupWindowsContainer, app: .shared)
        let hiddenPopup = TestWindow.new(id: 2, parent: ws.floatingWindowsContainer, app: .other)
        let minimized = TestWindow.new(id: 3, parent: macosMinimizedWindowsContainer, app: .shared)
        defer {
            popup.unbindFromParent()
            minimized.unbindFromParent()
        }
        let front = TestWindow.new(id: 4, parent: ws.floatingWindowsContainer, app: .shared)
        let back = TestWindow.new(id: 5, parent: ws.floatingWindowsContainer, app: .shared)

        let byNativeId: [CGWindowID: Window] = [
            10: popup,
            20: hiddenPopup,
            30: minimized,
            40: front,
            50: back,
        ]
        assertEquals(
            selectTopmostManagedWindow(fromOrderedWindowIds: [999, 10, 20, 30, 40, 50], windowForId: { byNativeId[$0] })?.windowId,
            front.windowId,
        )
        assertNil(
            selectTopmostManagedWindow(fromOrderedWindowIds: [999, 10, 20, 30], windowForId: { byNativeId[$0] }),
        )
    }
}

private func refresh(_ event: RefreshSessionEvent, _ optimisticPreLayout: OptimisticPreLayout) -> HeavyRefresh {
    HeavyRefresh(event: event, optimisticPreLayout: optimisticPreLayout)
}

private func describe(_ refresh: HeavyRefresh?) -> String? {
    refresh.map { "\($0.event) \($0.optimisticPreLayout)" }
}
