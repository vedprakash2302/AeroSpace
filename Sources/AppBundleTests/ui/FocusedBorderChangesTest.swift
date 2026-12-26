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

    @Test func actualMotionOverridesEdgeHitAndDuplicateReportsDoNotProlongADrag() {
        let start = Rect(topLeftX: 50, topLeftY: 60, width: 600, height: 500)
        let moved = Rect(topLeftX: 120, topLeftY: 90, width: 600, height: 500)
        var motion = BorderDragMotion(initialRect: start, grabbedEdge: true)
        let now = ContinuousClock.now
        #expect(motion.isResize)
        assertFalse(motion.record(start))
        assertTrue(motion.record(moved, at: now))
        #expect(!motion.isResize)
        let deadline = motion.revealDeadline(since: now)
        #expect(deadline <= now + .milliseconds(30))
        assertFalse(motion.record(moved, at: now + .milliseconds(15)))
        #expect(motion.revealDeadline(since: now) == deadline)
    }

    @Test func slowDragDoesNotRevealBetweenOnePointSteps() {
        var rect = Rect(topLeftX: 50, topLeftY: 60, width: 600, height: 500)
        var motion = BorderDragMotion(initialRect: rect)
        var now = ContinuousClock.now
        // WindowServer can report a burst of fine adjustments, then a much longer pause as the drag slows.
        for gap in [10, 10, 35, 10, 83, 342, 42, 25, 12, 50, 225, 17, 67, 183, 42, 291] {
            let next = now + .milliseconds(gap)
            #expect(motion.revealDeadline(since: now) > next)
            rect.topLeftX += 1
            motion.record(rect, at: next)
            now = next
        }
        #expect(motion.revealDeadline(since: now) <= now + .milliseconds(360))

        // The user flicks the same window. A previous long debounce must no longer apply.
        let flick = now + .milliseconds(10)
        rect.topLeftY += 12
        motion.record(rect, at: flick)
        #expect(motion.revealDeadline(since: flick) <= flick + .milliseconds(30))
    }

    @Test func steadyFineAdjustmentsUseABoundedDebounce() {
        var rect = Rect(topLeftX: 50, topLeftY: 60, width: 600, height: 500)
        var motion = BorderDragMotion(initialRect: rect)
        let start = ContinuousClock.now
        for step in 1 ... 10 {
            let now = start + .milliseconds(step * 75)
            rect.topLeftY -= 2 // Several points can arrive in a single report.
            motion.record(rect, at: now)
            let deadline = motion.revealDeadline(since: now)
            #expect(deadline > now + .milliseconds(75))
            #expect(deadline < now + .milliseconds(200))
        }
    }

    @Test func resizeKeepsItsTimingEvenWhenPositionAndSizeChangeSeparately() {
        let start = Rect(topLeftX: 50, topLeftY: 60, width: 600, height: 500)
        var motion = BorderDragMotion(initialRect: start)
        #expect(!motion.isResize)
        motion.record(Rect(topLeftX: 50, topLeftY: 60, width: 590, height: 500))
        #expect(motion.isResize)
        motion.record(Rect(topLeftX: 60, topLeftY: 60, width: 590, height: 500))
        #expect(motion.isResize)
        let now = ContinuousClock.now
        #expect(motion.revealDeadline(since: now) == now + .milliseconds(45))
    }

    @Test func commandResizeWaitsForRecenteringButCanShowAnExactMatchEarly() {
        let before = Rect(topLeftX: 100, topLeftY: 100, width: 600, height: 400)
        let wanted = Rect(topLeftX: 125, topLeftY: 125, width: 550, height: 350)
        let sizeOnly = Rect(topLeftX: 100, topLeftY: 100, width: 550, height: 350)
        let clamped = Rect(topLeftX: 125, topLeftY: 125, width: 580, height: 350)
        let centred = Rect(topLeftX: 110, topLeftY: 125, width: 580, height: 350)
        let request = FloatingResizeRequest(wanted, previous: nil)
        #expect(!request.canConfirm(before))
        #expect(!request.canConfirm(sizeOnly))
        #expect(!request.canConfirm(clamped))
        #expect(request.canConfirm(wanted))
        request.finish()
        #expect(request.canConfirm(centred))
    }

    @Test func repeatedCommandResizesDebounceOnlyTheBorder() {
        let large = Rect(topLeftX: 100, topLeftY: 100, width: 600, height: 400)
        let small = Rect(topLeftX: 125, topLeftY: 125, width: 550, height: 350)
        var now = ContinuousClock.now
        var request = FloatingResizeRequest(small, previous: nil, now: now)
        #expect(!request.preferObservation)
        request.preferObservation = true
        #expect(request.revealAt > now + .milliseconds(33))
        #expect(request.revealAt <= now + .milliseconds(45))
        for gap in [17, 32, 43, 65, 85, 95, 125] {
            now += .milliseconds(gap)
            let next = FloatingResizeRequest(large, previous: request, now: now)
            #expect(next.preferObservation)
            request.finish() // An earlier size read finishes out of order.
            #expect(!next.canConfirm(small))
            #expect(next.revealAt > now + .milliseconds(gap))
            #expect(next.revealAt <= now + .milliseconds(160))
            request = next
        }
        now += .milliseconds(500)
        let single = FloatingResizeRequest(small, previous: request, now: now)
        #expect(!single.preferObservation)
        #expect(single.revealAt <= now + .milliseconds(45))
    }

    @Test func movesHideImmediatelyEvenWhenResumingDuringFadeIn() throws {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let view = BorderView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        view.reveal(for: 7)
        for _ in 0 ..< 2 {
            view.hideForDrag(isEdgeResize: false)
            #expect(view.stroke.animation(forKey: "opacity") == nil)
            #expect(view.stroke.opacity == 0)
            view.reveal(for: 7)
            let fade = try #require(view.stroke.animation(forKey: "opacity") as? CABasicAnimation)
            #expect(fade.fromValue as? Float == 0)
            #expect(fade.toValue as? Float == 1)
        }
        view.hideForDrag(isEdgeResize: false)
        view.reveal(for: 8)
        #expect(view.stroke.animation(forKey: "opacity") == nil)
        #expect(view.stroke.opacity == 1)
    }

    @Test func resizeFadeSurvivesOrderChecksAndNeverChangesStrokeWidth() throws {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let view = BorderView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        view.setStyle(color: NSColor.systemPink.cgColor, width: 3, radius: 16)
        view.reveal(for: 7)
        #expect(view.stroke.animation(forKey: "opacity") == nil)
        view.hideForDrag(isEdgeResize: true)
        let fadeOut = try #require(view.stroke.animation(forKey: "opacity") as? CABasicAnimation)
        #expect(!view.isFadingOutAnotherWindow(than: 7))
        #expect(view.isFadingOutAnotherWindow(than: 8))
        #expect(fadeOut.toValue as? Float == 0)
        #expect(view.stroke.opacity == 0)
        view.reveal(for: 7)
        let fadeIn = try #require(view.stroke.animation(forKey: "opacity") as? CABasicAnimation)
        #expect(!view.isFadingOutAnotherWindow(than: 8))
        #expect(fadeIn.toValue as? Float == 1)
        #expect(view.stroke.opacity == 1)
        // An app can raise itself and the layout can change again before the first fade-in finishes.
        view.reveal(for: 7)
        #expect(view.stroke.animation(forKey: "opacity") === fadeIn)
        #expect(view.stroke.borderWidth == 3)
        view.reveal(for: 8)
        #expect(view.stroke.animation(forKey: "opacity") == nil)
        #expect(view.stroke.opacity == 1)
        view.hideForDrag(isEdgeResize: true)
        view.clear()
        #expect(!view.isFadingOutAnotherWindow(than: 8))
        #expect(view.stroke.animation(forKey: "opacity") == nil)
        #expect(view.stroke.opacity == 0)
        view.reveal(for: 8)
        #expect(view.stroke.animation(forKey: "opacity") == nil)
        #expect(view.stroke.opacity == 1)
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
