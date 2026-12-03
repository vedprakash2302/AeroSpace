@testable import AppBundle
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct WindowFrameChangeChecksTest {
    @Test func windowsAreCheckedTogether() {
        var checks = DeferredFrameChecks<Int, String>()
        checks.enqueue(1, "AXMoved")
        checks.enqueue(2, "AXResized")
        assertEquals(checks.takeForFlush(), ["AXMoved", "AXResized"])
        // Nothing is left over
        assertEquals(checks.takeForFlush(), [])
    }

    @Test func onceForEveryWindow() {
        var checks = DeferredFrameChecks<Int, String>()
        checks.enqueue(1, "AXMoved")
        checks.enqueue(2, "AXMoved")
        checks.enqueue(1, "AXResized")
        // The last notification counts
        assertEquals(checks.takeForFlush(), ["AXResized", "AXMoved"])
    }

    @Test func heldUntilTheSessionFocusedTheWindow() {
        var checks = DeferredFrameChecks<Int, String>()
        checks.hold()
        assertTrue(checks.isHeld)
        checks.enqueue(1, "AXMoved")
        // The flush on the next turn of the main actor
        assertEquals(checks.takeForFlush(), [])
        checks.enqueue(2, "AXMoved")
        // The release doesn't take them: the flush does, once the session is done with the turn of the main actor
        checks.release()
        assertFalse(checks.isHeld)
        assertTrue(checks.hasPending)
        assertEquals(checks.takeForFlush(), ["AXMoved", "AXMoved"])
        assertFalse(checks.hasPending)
        assertEquals(checks.takeForFlush(), [])
    }

    @Test func overlappingSessions() {
        var checks = DeferredFrameChecks<Int, String>()
        checks.hold()
        checks.hold()
        checks.enqueue(1, "AXMoved")
        checks.release()
        // The other session is still on its way to the focus
        assertTrue(checks.isHeld)
        assertEquals(checks.takeForFlush(), [])
        checks.release()
        assertEquals(checks.takeForFlush(), ["AXMoved"])
    }

    @Test func nothingToCheckAfterTheSession() {
        var checks = DeferredFrameChecks<Int, String>()
        assertFalse(checks.hasPending)
        checks.hold()
        checks.release()
        assertFalse(checks.hasPending)
        assertEquals(checks.takeForFlush(), [])
    }

    @Test func reportedDuringAFlush() {
        var checks = DeferredFrameChecks<Int, String>()
        checks.enqueue(1, "AXMoved")
        assertEquals(checks.takeForFlush(), ["AXMoved"])
        // While the window server is asked about the first window, e.g. the hide that follows the show
        checks.enqueue(1, "AXResized")
        checks.enqueue(2, "AXMoved")
        assertEquals(checks.takeForFlush(), ["AXResized", "AXMoved"])
    }

    @Test func refreshOnceForTheWindowsThatSomethingElseMoved() {
        assertNil(refreshNotif(notifs: [], outcomes: []))
        assertNil(refreshNotif(notifs: ["AXMoved", "AXResized"], outcomes: [.matchesOwnFrame, .matchesOwnFrame]))
        assertEquals(refreshNotif(notifs: ["AXMoved", "AXResized"], outcomes: [.changed, .matchesOwnFrame]), "AXMoved")
        assertEquals(refreshNotif(notifs: ["AXMoved", "AXResized", "AXMoved"], outcomes: [.changed, .changed, .matchesOwnFrame]), "AXResized")
    }

    @Test func onlyTheWindowsThatTakeAskingAreCheckedLater() {
        // E.g. a frame job is yet to report, or AeroSpace didn't set the frame. Nothing to ask the window server about
        assertEquals(frameCheckTiming(needsWindowServerRectCheck: false, mayBeDraggedWithMouse: false), .now)
        assertEquals(frameCheckTiming(needsWindowServerRectCheck: false, mayBeDraggedWithMouse: true), .now)
        // A drag doesn't wait
        assertEquals(frameCheckTiming(needsWindowServerRectCheck: true, mayBeDraggedWithMouse: true), .now)
        assertEquals(frameCheckTiming(needsWindowServerRectCheck: true, mayBeDraggedWithMouse: false), .later)
    }
}
