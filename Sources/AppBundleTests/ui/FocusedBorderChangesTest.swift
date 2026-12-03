@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite
struct FocusedBorderChangesTest {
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
        assertEquals(FocusedBorderChanges(from: state(), to: state(aboveNativeWindowId: 2)), [.order])
    }

    @Test func everythingChanged() {
        let new = state(frame: NSRect(x: 5, y: 5, width: 50, height: 50), width: 4, aboveNativeWindowId: 3)
        assertEquals(FocusedBorderChanges(from: state(), to: new), [.frame, .style, .order])
    }
}

private func state(
    frame: NSRect = NSRect(x: 0, y: 0, width: 100, height: 100),
    color: RgbaColor = RgbaColor(red: 255, green: 0, blue: 0, alpha: 255),
    width: Int = 2,
    radius: Int = 8,
    aboveNativeWindowId: UInt32 = 1,
) -> FocusedBorderState {
    FocusedBorderState(frame: frame, color: color, width: width, radius: radius, aboveNativeWindowId: aboveNativeWindowId)
}
