@testable import AppBundle
import AppKit
import Common
import Testing

@Suite
struct FocusedBorderAppStateTest {
    private let now = ContinuousClock.now

    @Test func onlyFreshConflictsCanUndoAnUnacknowledgedWindowSwitch() {
        var state = FocusedBorderAppState()
        state.appActivated(1)
        state.activatedByAeroSpace(1, windowId: 2, now: now)
        let early = state.beginFocusSample(now: now + .milliseconds(10))
        state.recordFocusSample(early, pid: 1, windowId: 1)
        assertFalse(state.shouldReconcile(1, insteadOf: 2, pid: 1))
        let late = state.beginFocusSample(now: now + .seconds(1))
        _ = state.beginFocusSample(now: now + .seconds(1)) // Newer request timed out
        state.recordFocusSample(late, pid: 1, windowId: 1)
        assertFalse(state.shouldReconcile(1, insteadOf: 2, pid: 1))
        let fresh = state.beginFocusSample(now: now + .seconds(1))
        state.recordFocusSample(fresh, pid: 1, windowId: 1)
        assertFalse(state.shouldReconcile(1, insteadOf: 3, pid: 1))
        assertTrue(state.shouldReconcile(1, insteadOf: 2, pid: 1))
        assertFalse(state.shouldReconcile(1, insteadOf: 2, pid: 1))
    }

    @Test func acknowledgedOrSupersededWindowSwitchCannotReclaimFocus() {
        var state = FocusedBorderAppState()
        state.appActivated(1)
        state.activatedByAeroSpace(1, windowId: 2, now: now)
        let sample = state.beginFocusSample(now: now)
        state.recordFocusSample(sample, pid: 1, windowId: 2)
        #expect(state.expectedWindow == nil)
        state.activatedByAeroSpace(1, windowId: 3, now: now)
        let late = state.beginFocusSample(now: now + .seconds(1))
        state.appActivated(2)
        state.recordFocusSample(late, pid: 1, windowId: 1)
        assertFalse(state.shouldReconcile(1, insteadOf: 3, pid: 1))
    }

    @Test func desktopInTheSameAppDoesNotKeepTheOldWindowBorder() {
        var state = FocusedBorderAppState()
        state.appActivated(1)
        let sample = state.beginFocusSample()
        state.recordFocusSample(sample, pid: 1, windowId: nil)
        assertEquals(state.frontmostPid, 1)
        assertFalse(state.isInUse(1, at: now))
        let focus = state.beginFocusSample()
        state.recordFocusSample(focus, pid: 1, windowId: 10)
        assertTrue(state.isInUse(1, at: now))
    }

    @Test func delayedWindowlessReplyCannotOverrideActivationOrANewerSample() {
        var state = FocusedBorderAppState()
        state.appActivated(1)
        let stale = state.beginFocusSample()
        state.activatedByAeroSpace(1, now: now)
        state.recordFocusSample(stale, pid: 1, windowId: nil)
        assertTrue(state.isInUse(1, at: now + .seconds(1)))
        let old = state.beginFocusSample()
        _ = state.beginFocusSample() // A timeout doesn't disqualify the window either
        state.recordFocusSample(old, pid: 1, windowId: nil)
        assertTrue(state.isInUse(1, at: now + .seconds(1)))
    }

    @Test func explicitActivationHasTimeToAcquireNativeFocus() {
        var state = FocusedBorderAppState()
        state.appActivated(1)
        state.activatedByAeroSpace(1, now: now)
        let sample = state.beginFocusSample()
        state.recordFocusSample(sample, pid: 1, windowId: nil)
        assertTrue(state.isInUse(1, at: now))
        assertFalse(state.isInUse(1, at: now + FocusedBorderAppState.optimisticActivationTtl))
        state.appActivated(2)
        state.appActivated(1)
        assertTrue(state.isInUse(1, at: now + .seconds(2)))
    }

    @Test func activation() {
        var state = FocusedBorderAppState()
        assertFalse(state.isInUse(1, at: now))
        state.appActivated(1)
        assertTrue(state.isInUse(1, at: now))
        state.appActivated(2)
        assertFalse(state.isInUse(1, at: now))
        assertTrue(state.isInUse(2, at: now))
    }

    @Test func hideAndUnhide() {
        var state = FocusedBorderAppState()
        state.appActivated(1)
        state.appHidden(1)
        assertEquals(state.frontmostPid, 1)
        assertFalse(state.isInUse(1, at: now))
        state.appUnhidden(1)
        assertTrue(state.isInUse(1, at: now))
        // An activated app isn't hidden anymore
        state.appHidden(1)
        state.appActivated(1)
        assertTrue(state.isInUse(1, at: now))
        assertEquals(state.hiddenPids, [])
    }

    @Test func termination() {
        var state = FocusedBorderAppState()
        state.appHidden(2)
        state.appActivated(1)
        state.appTerminated(2)
        assertEquals(state.hiddenPids, [])
        assertEquals(state.frontmostPid, 1)
        state.appTerminated(1)
        assertNil(state.frontmostPid)
        assertFalse(state.isInUse(1, at: now))
        // Its optimistic activation is gone too
        state.activatedByAeroSpace(3, now: now)
        state.appTerminated(3)
        assertNil(state.frontmostPid(at: now))
    }

    @Test func lockScreen() {
        var state = FocusedBorderAppState()
        state.appActivated(1)
        let lockScreenPid: pid_t = 99
        state.appActivated(lockScreenPid)
        assertFalse(state.isInUse(1, at: now))
        // Unlocked
        state.appActivated(1)
        assertTrue(state.isInUse(1, at: now))
    }

    @Test func optimisticActivation() {
        var state = FocusedBorderAppState()
        state.appActivated(1)
        state.activatedByAeroSpace(2, now: now)
        // Before macOS tells
        assertTrue(state.isInUse(2, at: now + .milliseconds(100)))
        assertFalse(state.isInUse(1, at: now + .milliseconds(100)))
        assertEquals(state.frontmostPid, 1)
        // macOS tells
        state.appActivated(2)
        assertNil(state.optimisticFrontmost)
        assertTrue(state.isInUse(2, at: now + .seconds(10)))
    }

    @Test func realActivationOverridesTheOptimisticOne() {
        var state = FocusedBorderAppState()
        state.appActivated(1)
        state.activatedByAeroSpace(2, now: now)
        // E.g. a launcher took the focus right after
        state.appActivated(3)
        assertTrue(state.isInUse(3, at: now + .milliseconds(1)))
        assertFalse(state.isInUse(2, at: now + .milliseconds(1)))
    }

    @Test func optimisticActivationExpires() {
        var state = FocusedBorderAppState()
        state.appActivated(1)
        state.activatedByAeroSpace(2, now: now)
        let ttl = FocusedBorderAppState.optimisticActivationTtl
        assertEquals(ttl, .milliseconds(500))
        assertTrue(state.isInUse(2, at: now + ttl - .milliseconds(1)))
        // E.g. the activation failed
        assertFalse(state.isInUse(2, at: now + ttl))
        assertTrue(state.isInUse(1, at: now + ttl))
        // A newer activation starts over
        state.activatedByAeroSpace(2, now: now + ttl)
        assertTrue(state.isInUse(2, at: now + ttl + .milliseconds(400)))
    }

    @Test func optimisticActivationOfAHiddenApp() {
        var state = FocusedBorderAppState()
        state.appActivated(1)
        state.appHidden(2)
        state.activatedByAeroSpace(2, now: now)
        // Shown once macOS tells
        assertFalse(state.isInUse(2, at: now))
        state.appUnhidden(2)
        assertTrue(state.isInUse(2, at: now))
    }

    @Test func seed() {
        var state = FocusedBorderAppState()
        state.appActivated(1)
        state.appHidden(2)
        state.seed(frontmostPid: 3, hiddenPids: [4])
        assertEquals(state.frontmostPid, 3)
        assertEquals(state.hiddenPids, [4])
        assertTrue(state.isInUse(3, at: now))
        assertFalse(state.isInUse(4, at: now))
        // An activation that macOS is yet to tell about still counts
        state.activatedByAeroSpace(5, now: now)
        state.seed(frontmostPid: 3, hiddenPids: [])
        assertTrue(state.isInUse(5, at: now))
        assertTrue(state.isInUse(3, at: now + FocusedBorderAppState.optimisticActivationTtl))
        // Nothing in front, e.g. while the session is switched out
        state.seed(frontmostPid: nil, hiddenPids: [])
        assertNil(state.frontmostPid(at: now + .seconds(1)))
    }
}
