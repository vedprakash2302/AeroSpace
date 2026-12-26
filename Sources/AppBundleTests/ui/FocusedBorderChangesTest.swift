@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite
struct FocusedBorderChangesTest {
    @Test func firstPointerMovementCoversTheToolbarAndResizeHandles() {
        let popup = Rect(topLeftX: 248, topLeftY: 164, width: 1210, height: 867)
        assertTrue(isBorderDragStart(CGPoint(x: 529, y: 202), frame: popup))
        assertTrue(isBorderDragStart(CGPoint(x: 244, y: 400), frame: popup))
        assertTrue(isBorderDragStart(CGPoint(x: 760, y: 1036), frame: popup))
        assertFalse(isBorderDragStart(CGPoint(x: 720, y: 344), frame: popup)) // Select text inside the app
        assertFalse(isBorderDragStart(CGPoint(x: 120, y: 194), frame: popup)) // Another window
    }

    @Test func onlyTheEdgesResize() {
        let window = Rect(topLeftX: 248, topLeftY: 164, width: 1210, height: 867)
        assertTrue(isResizeGrab(CGPoint(x: 1462, y: 500), frame: window)) // Right edge, from outside
        assertTrue(isResizeGrab(CGPoint(x: 250, y: 500), frame: window))
        assertTrue(isResizeGrab(CGPoint(x: 700, y: 1035), frame: window))
        assertTrue(isResizeGrab(CGPoint(x: 1460, y: 1033), frame: window)) // Corner
        assertFalse(isResizeGrab(CGPoint(x: 700, y: 190), frame: window)) // Title bar: a move
        assertFalse(isResizeGrab(CGPoint(x: 700, y: 500), frame: window))
        assertFalse(isResizeGrab(CGPoint(x: 1480, y: 500), frame: window)) // Another tile
    }

    @Test func liveResizeOutlastsLateStepsOfTheApp() {
        let t0 = ContinuousClock.now
        func isSettled(changed: Int, pending: Bool = false, now: Int) -> Bool {
            LiveResizePolicy.isSettled(releasedAt: t0, changedAt: t0 + .milliseconds(changed), isFramePending: pending, now: t0 + .milliseconds(now))
        }
        assertFalse(isSettled(changed: 0, now: 200))
        assertTrue(isSettled(changed: 0, now: 300))
        assertFalse(isSettled(changed: 200, now: 400)) // The app took another step
        assertFalse(isSettled(changed: 0, pending: true, now: 900))
        assertTrue(isSettled(changed: 1990, pending: true, now: 2000)) // Never forever
    }

    @Test func dragOnDisplayLeftOfAndAboveMain() {
        let frame = Rect(topLeftX: -1800, topLeftY: -400, width: 1400, height: 960)
        assertTrue(isBorderDragStart(CGPoint(x: -1720, y: -378), frame: frame))
        assertFalse(isBorderDragStart(CGPoint(x: 80, y: 22), frame: frame))
    }

    @Test func cmdCtrlGestureWindowDragCoversContentWithoutBreakingTextSelection() {
        let popup = Rect(topLeftX: 248, topLeftY: 164, width: 1210, height: 867)
        let contentPoint = CGPoint(x: 720, y: 500)
        assertFalse(isBorderDragStart(contentPoint, frame: popup, gestureWindowDrag: false))
        assertTrue(isBorderDragStart(contentPoint, frame: popup, gestureWindowDrag: true))
        // Exterior resize halo still works when modifiers are held; distant points stay false.
        assertTrue(isBorderDragStart(CGPoint(x: 244, y: 500), frame: popup, gestureWindowDrag: true))
        assertFalse(isBorderDragStart(CGPoint(x: 100, y: 500), frame: popup, gestureWindowDrag: true))
    }

    @Test func tapMouseButtonStateBeatsAppKitRaceAndExpiresSafely() {
        let t0 = ContinuousClock.now
        let unknown = TapMouseButtonState()
        assertFalse(unknown.isLeftButtonDown(now: t0, systemPressedMouseButtons: { 0 }))
        assertTrue(unknown.isLeftButtonDown(now: t0, systemPressedMouseButtons: { 1 }))

        // Three-finger drag emits leftMouseDown + leftMouseDragged 8–16 µs apart before AppKit flips pressedMouseButtons.
        var queriedSystem = false
        let pressed = TapMouseButtonState(isDown: true, changedAt: t0)
        assertTrue(pressed.isLeftButtonDown(now: t0 + .microseconds(16), systemPressedMouseButtons: { queriedSystem = true; return 0 }))
        assertFalse(queriedSystem) // Override avoids querying AppKit within the override window
        assertFalse(pressed.isLeftButtonDown(now: t0 + TapMouseButtonState.overrideWindow, systemPressedMouseButtons: { 0 }))
        assertTrue(pressed.isLeftButtonDown(now: t0 + TapMouseButtonState.overrideWindow, systemPressedMouseButtons: { 1 }))

        // Tap sees leftMouseUp 20–37 ms before AppKit updates pressedMouseButtons.
        let released = TapMouseButtonState(isDown: false, changedAt: t0)
        assertFalse(released.isLeftButtonDown(now: t0 + .milliseconds(30), systemPressedMouseButtons: { 1 }))
        assertTrue(released.isLeftButtonDown(now: t0 + TapMouseButtonState.overrideWindow, systemPressedMouseButtons: { 1 }))
    }

    @Test func shortTiledDragRejectsUnsnappedFreeDragFrameAgainstPreDragAppliedAt() {
        let t0 = ContinuousClock.now
        let slot = Rect(topLeftX: 28, topLeftY: 49, width: 1672, height: 1039)
        let freeDrag = Rect(topLeftX: 180, topLeftY: 160, width: 1672, height: 1039)
        let clampedSettled = Rect(topLeftX: 28, topLeftY: 49, width: 1680, height: 1039)
        let preDragAppliedAt = t0 - .seconds(5)
        let postDragAppliedAt = t0 + .milliseconds(12)

        // Unmoved tile (matching slot or clamped settled rect) restores immediately.
        assertTrue(canConfirmBorderAfterTiledDrag(
            observedRect: slot,
            layoutRect: slot,
            settledRect: nil,
            appliedAt: preDragAppliedAt,
            dragEndedAt: t0,
        ))
        assertTrue(canConfirmBorderAfterTiledDrag(
            observedRect: clampedSettled,
            layoutRect: slot,
            settledRect: clampedSettled,
            appliedAt: preDragAppliedAt,
            dragEndedAt: t0,
        ))
        // Moved free-drag tile must NOT confirm against a stale pre-drag appliedAt.
        assertFalse(canConfirmBorderAfterTiledDrag(
            observedRect: freeDrag,
            layoutRect: slot,
            settledRect: slot,
            appliedAt: preDragAppliedAt,
            dragEndedAt: t0,
        ))
        // Once a post-drag layout frame job applies, confirmation is allowed.
        assertTrue(canConfirmBorderAfterTiledDrag(
            observedRect: clampedSettled,
            layoutRect: slot,
            settledRect: nil,
            appliedAt: postDragAppliedAt,
            dragEndedAt: t0,
        ))
    }

    @Test func floatingThreeFingerDragSettlePolicy() {
        assertTrue(DragSettlePolicy.shouldSettleWhileButtonHeld(
            isFloating: true,
            isLikelyThreeFingerDrag: true,
            isThreeFingerDragEnabled: true,
        ))
        // Never restore border mid-drag on a tiled window before snap layout runs.
        assertFalse(DragSettlePolicy.shouldSettleWhileButtonHeld(
            isFloating: false,
            isLikelyThreeFingerDrag: true,
            isThreeFingerDragEnabled: true,
        ))
        // Never restore mid-drag while the user physically holds a mouse button.
        assertFalse(DragSettlePolicy.shouldSettleWhileButtonHeld(
            isFloating: true,
            isLikelyThreeFingerDrag: false,
            isThreeFingerDragEnabled: true,
        ))
        assertFalse(DragSettlePolicy.shouldSettleWhileButtonHeld(
            isFloating: true,
            isLikelyThreeFingerDrag: true,
            isThreeFingerDragEnabled: false,
        ))
    }

    @Test func settlingCheckScheduleProbesPromptlyThenConfirmsClamps() {
        let anchor = ContinuousClock.now
        let appliedAt = anchor
        // Fast post-apply probes catch normal 1–3 frame WindowServer commits without waiting 80 ms.
        for (idx, delay) in SettlingCheckSchedule.postApplyProbeDelays.enumerated() {
            assertEquals(
                SettlingCheckSchedule.nextDeadline(probeIndex: idx, anchor: anchor, appliedAt: appliedAt, now: anchor),
                anchor + delay,
            )
        }
        // Clamped tiles jump straight to the 100 ms grace boundary instead of waiting for the 230 ms check.
        assertEquals(
            SettlingCheckSchedule.nextDeadline(
                probeIndex: SettlingCheckSchedule.postApplyProbeDelays.count,
                anchor: anchor,
                appliedAt: appliedAt,
                now: anchor + .milliseconds(45),
            ),
            appliedAt + SettlingCheckSchedule.clampConfirmationDelay,
        )
        assertEquals(
            SettlingCheckSchedule.nextDeadline(
                probeIndex: SettlingCheckSchedule.postApplyProbeDelays.count,
                anchor: anchor,
                appliedAt: appliedAt,
                now: appliedAt + SettlingCheckSchedule.clampConfirmationDelay,
            ),
            nil,
        )
        // If the frame already applied 98 ms ago, cap the first probe at the clamp boundary.
        let earlierApplied = anchor - .milliseconds(98)
        assertEquals(
            SettlingCheckSchedule.nextDeadline(probeIndex: 0, anchor: anchor, appliedAt: earlierApplied, now: anchor),
            earlierApplied + SettlingCheckSchedule.clampConfirmationDelay,
        )
    }

    @Test func popupAppearingBetweenActivationAndFirstRaise() {
        let checks = borderCheckTimes(immediately: true, floating: true)
        for ms in 1 ... 79 {
            let visibleAt = Duration.milliseconds(ms)
            let next = checks.first { $0 >= visibleAt } ?? .seconds(1)
            assertTrue(next - visibleAt <= .milliseconds(8))
        }
        // Fast checks stop after success. Preserve the ordinary late raises, including after style changes.
        let afterSuccess = checks.filter { shouldCheckBorder(at: $0, elapsed: .milliseconds(34), hasBorder: true) && $0 > .zero }
        assertEquals(afterSuccess, borderCheckTimes(immediately: false, floating: true))
        assertEquals(checks.last, .milliseconds(530))
        assertFalse(shouldCheckBorder(at: .milliseconds(16), elapsed: .milliseconds(21), hasBorder: false))
        assertEquals(borderCheckTimes(immediately: true, floating: false), [.zero] + afterSuccess)
    }

    @Test func hiddenBorderNeedsEverything() {
        assertEquals(FocusedBorderChanges(from: nil, to: state()), [.frame, .style, .order])
    }

    @Test func noOp() {
        assertTrue(FocusedBorderChanges(from: state(), to: state()).isEmpty)
        assertTrue(FocusedBorderChanges(from: state(), to: state(), orderInvalidated: false).isEmpty)
    }

    @Test func orderInvalidated() {
        assertEquals(FocusedBorderChanges(from: state(), to: state(), orderInvalidated: true), [.order])
        assertEquals(FocusedBorderChanges(from: nil, to: state(), orderInvalidated: true), [.frame, .style, .order])
        assertEquals(FocusedBorderChanges(from: state(), to: state(width: 3), orderInvalidated: true), [.style, .order])
    }

    @Test func frameChanged() {
        assertEquals(FocusedBorderChanges(from: state(), to: state(frame: NSRect(x: 1, y: 0, width: 100, height: 100))), [.frame, .order])
        assertEquals(FocusedBorderChanges(from: state(), to: state(frame: NSRect(x: 0, y: 0, width: 100, height: 101))), [.frame, .order])
    }

    @Test func styleChanged() {
        assertEquals(FocusedBorderChanges(from: state(), to: state(color: RgbaColor(red: 0, green: 0, blue: 0, alpha: 255))), [.style, .order])
        assertEquals(FocusedBorderChanges(from: state(), to: state(width: 3)), [.style, .order])
        assertEquals(FocusedBorderChanges(from: state(), to: state(radius: 12)), [.style, .order])
    }

    @Test func onlyOrderChanged() {
        assertEquals(FocusedBorderChanges(from: state(), to: state(belowNativeWindowId: 2)), [.order])
        var constrained = state()
        constrained.drawAbove = true
        assertEquals(FocusedBorderChanges(from: state(), to: constrained), [.order])
        assertEquals(FocusedBorderChanges(from: constrained, to: state()), [.order])
    }

    @Test func everythingChanged() {
        let new = state(frame: NSRect(x: 5, y: 5, width: 50, height: 50), width: 4, belowNativeWindowId: 3)
        assertEquals(FocusedBorderChanges(from: state(), to: new), [.frame, .style, .order])
    }

    @Test func axNotificationsInvalidatingOrder() {
        assertTrue(shouldInvalidateFocusedBorderOrder(forAxNotification: kAXFocusedWindowChangedNotification))
        assertTrue(shouldInvalidateFocusedBorderOrder(forAxNotification: kAXMainWindowChangedNotification))
        assertFalse(shouldInvalidateFocusedBorderOrder(forAxNotification: kAXWindowCreatedNotification))
        assertFalse(shouldInvalidateFocusedBorderOrder(forAxNotification: kAXMovedNotification))
    }
}

private func state(
    frame: NSRect = NSRect(x: 0, y: 0, width: 100, height: 100),
    color: RgbaColor = RgbaColor(red: 255, green: 0, blue: 0, alpha: 255),
    width: Int = 2,
    radius: Int = 8,
    belowNativeWindowId: UInt32 = 1,
) -> FocusedBorderState {
    FocusedBorderState(frame: frame, color: color, width: width, radius: radius, belowNativeWindowId: belowNativeWindowId)
}
