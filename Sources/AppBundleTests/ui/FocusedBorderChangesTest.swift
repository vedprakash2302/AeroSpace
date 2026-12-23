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

    @Test func dragOnDisplayLeftOfAndAboveMain() {
        let frame = Rect(topLeftX: -1800, topLeftY: -400, width: 1400, height: 960)
        assertTrue(isBorderDragStart(CGPoint(x: -1720, y: -378), frame: frame))
        assertFalse(isBorderDragStart(CGPoint(x: 80, y: 22), frame: frame))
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
