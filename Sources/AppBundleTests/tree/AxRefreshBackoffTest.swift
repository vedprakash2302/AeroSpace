@testable import AppBundle
import Common
import Testing

@Suite
struct AxRefreshBackoffTest {
    @Test func healthyProbeNeverSkipsAfterCompletion() {
        var backoff = AxRefreshBackoff()
        let t0 = ContinuousClock.now

        assertFalse(backoff.shouldSkipBackgroundProbe(now: t0))
        backoff.beginProbe()
        // While a probe is already running on the app's AX thread, duplicate background probes are skipped
        assertTrue(backoff.shouldSkipBackgroundProbe(now: t0))
        backoff.endProbeSucceeded()
        assertFalse(backoff.shouldSkipBackgroundProbe(now: t0))
        assertEquals(backoff.consecutiveTimeouts, 0)
        assertNil(backoff.backoffUntil)
    }

    @Test func exponentialBackoffCapsAtMaxDelayAndResetsOnSuccess() {
        var backoff = AxRefreshBackoff()
        let t0 = ContinuousClock.now

        // 1st timeout -> 2s
        backoff.beginProbe()
        backoff.endProbeTimedOut(now: t0)
        assertEquals(backoff.consecutiveTimeouts, 1)
        assertTrue(backoff.shouldSkipBackgroundProbe(now: t0 + .seconds(1)))
        assertFalse(backoff.shouldSkipBackgroundProbe(now: t0 + .seconds(2)))

        // 2nd timeout -> 4s
        let t1 = t0 + .seconds(2)
        backoff.beginProbe()
        backoff.endProbeTimedOut(now: t1)
        assertEquals(backoff.consecutiveTimeouts, 2)
        assertTrue(backoff.shouldSkipBackgroundProbe(now: t1 + .seconds(3)))
        assertFalse(backoff.shouldSkipBackgroundProbe(now: t1 + .seconds(4)))

        // 3rd timeout -> 8s
        let t2 = t1 + .seconds(4)
        backoff.beginProbe()
        backoff.endProbeTimedOut(now: t2)
        assertEquals(backoff.consecutiveTimeouts, 3)
        assertTrue(backoff.shouldSkipBackgroundProbe(now: t2 + .seconds(7)))
        assertFalse(backoff.shouldSkipBackgroundProbe(now: t2 + .seconds(8)))

        // 4th timeout -> capped at 10s
        let t3 = t2 + .seconds(8)
        backoff.beginProbe()
        backoff.endProbeTimedOut(now: t3)
        assertEquals(backoff.consecutiveTimeouts, 4)
        assertTrue(backoff.shouldSkipBackgroundProbe(now: t3 + .seconds(9)))
        assertFalse(backoff.shouldSkipBackgroundProbe(now: t3 + .seconds(10)))

        // Success clears backoff completely
        let t4 = t3 + .seconds(10)
        backoff.beginProbe()
        backoff.endProbeSucceeded()
        assertEquals(backoff.consecutiveTimeouts, 0)
        assertNil(backoff.backoffUntil)
        assertFalse(backoff.shouldSkipBackgroundProbe(now: t4))
    }

    @Test func cancellationClearsInFlightWithoutRecordingTimeout() {
        var backoff = AxRefreshBackoff()
        let t0 = ContinuousClock.now

        backoff.beginProbe()
        assertTrue(backoff.shouldSkipBackgroundProbe(now: t0))
        backoff.endProbeCancelled()
        assertFalse(backoff.shouldSkipBackgroundProbe(now: t0))
        assertEquals(backoff.consecutiveTimeouts, 0)
        assertNil(backoff.backoffUntil)
    }

    @Test func resetBackoffClearsCooldownImmediately() {
        var backoff = AxRefreshBackoff()
        let t0 = ContinuousClock.now

        backoff.beginProbe()
        backoff.endProbeTimedOut(now: t0)
        assertTrue(backoff.shouldSkipBackgroundProbe(now: t0 + .milliseconds(100)))

        backoff.resetBackoff()
        assertFalse(backoff.shouldSkipBackgroundProbe(now: t0 + .milliseconds(100)))
        assertEquals(backoff.consecutiveTimeouts, 0)
        assertNil(backoff.backoffUntil)
    }
}
