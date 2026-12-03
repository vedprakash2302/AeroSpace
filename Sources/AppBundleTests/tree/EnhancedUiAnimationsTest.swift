@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct EnhancedUiAnimationsTest {
    @Test func switchedBackOnOnlyAfterADelay() throws {
        let (app, timers, animations) = setUp(isEnhancedUi: true)
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) { app.log.append("move") }
        assertEquals(app.log, ["read", "off", "move"])
        assertEquals(timers.active.map(\.delay), [EnhancedUiAnimations.restoreDelay])

        timers.fireActive()
        assertEquals(app.log, ["read", "off", "move", "on"])
        assertEquals(app.isEnhancedUi, true)
        assertTrue(timers.active.isEmpty)
    }

    @Test func movesInARowSwitchItOffOnce() throws {
        let clock = FakeClock()
        let (app, timers, animations) = setUp(isEnhancedUi: true, clock: clock)
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) { app.log.append("move") }
        clock.advance(EnhancedUiAnimations.recentDisableWindow)
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) { app.log.append("move") }
        assertEquals(app.log, ["read", "off", "move", "read", "move"])
        // The delay starts again
        assertEquals(timers.all.count, 2)
        assertTrue(timers.all[0].isCancelled)
        assertEquals(timers.active.count, 1)

        timers.fireActive()
        assertEquals(app.log, ["read", "off", "move", "read", "move", "on"])
    }

    @Test func switchedOnBySomethingElseMeanwhile() throws {
        let clock = FakeClock()
        let (app, timers, animations) = setUp(isEnhancedUi: true, clock: clock)
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) { app.log.append("move") }
        clock.advance(.milliseconds(150))
        app.isEnhancedUi = true
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) { app.log.append("move") }
        assertEquals(app.log, ["read", "off", "move", "read", "off", "move"])
        assertEquals(timers.active.count, 1)

        timers.fireActive()
        assertEquals(app.log.last, "on")
        assertEquals(app.log.count(where: { $0 == "on" }), 1)
    }

    @Test func restoredOnce() throws {
        let clock = FakeClock()
        let (app, timers, animations) = setUp(isEnhancedUi: true, clock: clock)
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) {}
        clock.advance(.milliseconds(150))
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) {}
        // A timer that fires even though it was cancelled, e.g. in the same run loop pass
        timers.all[0].action()
        assertEquals(app.log, ["read", "off", "read"])

        timers.all[1].action()
        timers.all[1].action()
        assertEquals(app.log, ["read", "off", "read", "on"])
    }

    @Test func nothingToRestoreIfItWasOff() throws {
        for isEnhancedUi in [false, nil] {
            let (app, timers, animations) = setUp(isEnhancedUi: isEnhancedUi)
            try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) { app.log.append("move") }
            assertEquals(app.log, ["read", "move"])
            assertTrue(timers.all.isEmpty)
        }
    }

    @Test func terminationRestoresRightAway() throws {
        let (app, timers, animations) = setUp(isEnhancedUi: true)
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) { app.log.append("move") }
        animations.withAnimationsDisabledForTermination(app) { app.log.append("move") }
        assertEquals(app.log, ["read", "off", "move", "read", "move", "on"])
        assertTrue(timers.active.isEmpty)

        timers.all[0].action()
        assertEquals(app.log.count(where: { $0 == "on" }), 1)
    }

    @Test func terminationOfAnAppThatWasNotMoved() {
        let (app, timers, animations) = setUp(isEnhancedUi: true)
        animations.withAnimationsDisabledForTermination(app) { app.log.append("move") }
        assertEquals(app.log, ["read", "off", "move", "on"])
        assertTrue(timers.all.isEmpty)
    }

    @Test func restoreNowCancelsTheTimer() throws {
        let (app, timers, animations) = setUp(isEnhancedUi: true)
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) {}
        animations.restoreNow(app)
        assertEquals(app.log, ["read", "off", "on"])
        assertTrue(timers.active.isEmpty)

        timers.all[0].action()
        animations.restoreNow(app)
        assertEquals(app.log, ["read", "off", "on"])
    }

    @Test func cancelRestoreForAppThatIsGone() throws {
        let (app, timers, animations) = setUp(isEnhancedUi: true)
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) {}
        animations.cancelRestore()
        assertTrue(timers.active.isEmpty)
        timers.all[0].action()
        assertEquals(app.log, ["read", "off"])
    }

    @Test func cancelledJobStillRestores() {
        let (app, timers, animations) = setUp(isEnhancedUi: true)
        let job = RunLoopJob(.cancellable)
        job.cancel()
        #expect(throws: CancellationError.self) {
            try animations.withAnimationsDisabled(app, job) { app.log.append("move") }
        }
        assertEquals(app.log, ["read", "off"])
        assertEquals(timers.active.count, 1)
        timers.fireActive()
        assertEquals(app.log, ["read", "off", "on"])
    }

    @Test func movesWithinABurstDontAskAgain() throws {
        let clock = FakeClock()
        let (app, timers, animations) = setUp(isEnhancedUi: true, clock: clock)
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) { app.log.append("move") }
        clock.advance(.milliseconds(40))
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) { app.log.append("move") }
        clock.advance(.milliseconds(40))
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) { app.log.append("move") }
        assertEquals(app.log, ["read", "off", "move", "move", "move"])
        // The delay still starts again
        assertEquals(timers.all.count, 3)
        assertEquals(timers.active.count, 1)
        timers.fireActive()
        assertEquals(app.log, ["read", "off", "move", "move", "move", "on"])
    }

    @Test func askedAgainOnceTheBurstIsOver() throws {
        let clock = FakeClock()
        let (app, _, animations) = setUp(isEnhancedUi: true, clock: clock)
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) {}
        clock.advance(.milliseconds(60))
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) {}
        // Counted from the last time the app was asked, so that something else switching it on is noticed
        clock.advance(.milliseconds(40))
        app.isEnhancedUi = true
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) {}
        assertEquals(app.log, ["read", "off", "read", "off"])
        clock.advance(.milliseconds(99))
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) {}
        assertEquals(app.log, ["read", "off", "read", "off"])
    }

    @Test func askedAgainAfterTheRestore() throws {
        let clock = FakeClock()
        let (app, timers, animations) = setUp(isEnhancedUi: true, clock: clock)
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) {}
        animations.restoreNow(app)
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) {}
        assertEquals(app.log, ["read", "off", "on", "read", "off"])
        // The timer too
        timers.fireActive()
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) {}
        assertEquals(app.log, ["read", "off", "on", "read", "off", "on", "read", "off"])
    }

    @Test func nothingToSkipIfItWasOff() throws {
        let clock = FakeClock()
        let (app, _, animations) = setUp(isEnhancedUi: false, clock: clock)
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) {}
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) {}
        assertEquals(app.log, ["read", "read"])
    }

    @Test func terminationAlwaysAsks() throws {
        let clock = FakeClock()
        let (app, timers, animations) = setUp(isEnhancedUi: true, clock: clock)
        try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) {}
        animations.withAnimationsDisabledForTermination(app) { app.log.append("move") }
        assertEquals(app.log, ["read", "off", "read", "move", "on"])
        assertTrue(timers.active.isEmpty)
    }

    @Test func failedMoveStillRestores() {
        let (app, timers, animations) = setUp(isEnhancedUi: true)
        #expect(throws: CancellationError.self) {
            try animations.withAnimationsDisabled(app, RunLoopJob(.cancellable)) { throw CancellationError() }
        }
        assertEquals(timers.active.count, 1)
    }
}

private func setUp(isEnhancedUi: Bool?, clock: FakeClock = FakeClock()) -> (FakeAxApp, FakeTimers, EnhancedUiAnimations) {
    let app = FakeAxApp(isEnhancedUi: isEnhancedUi)
    let timers = FakeTimers()
    return (app, timers, EnhancedUiAnimations(scheduleTimer: timers.schedule, now: { clock.now }))
}

private final class FakeClock {
    private(set) var now = ContinuousClock.now

    func advance(_ duration: Duration) {
        now += duration
    }
}

private final class FakeAxApp: AxFrameElement {
    /// Nil if the app doesn't tell
    var isEnhancedUi: Bool?
    var log: [String] = []

    init(isEnhancedUi: Bool?) { self.isEnhancedUi = isEnhancedUi }

    func getIndividual<Attr: ReadableAttr>(_ attr: Attr) -> Attr.T? {
        check(attr.key == Ax.enhancedUserInterfaceAttr.key)
        log.append("read")
        return isEnhancedUi as? Attr.T
    }

    func set<Attr: WritableAttr>(_ attr: Attr, _ value: Attr.T) -> Bool {
        check(attr.key == Ax.enhancedUserInterfaceAttr.key)
        let value = value as! Bool
        log.append(value ? "on" : "off")
        isEnhancedUi = value
        return true
    }
}

private final class FakeTimer {
    let delay: TimeInterval
    let action: () -> ()
    var isCancelled = false

    init(delay: TimeInterval, action: @escaping () -> ()) {
        self.delay = delay
        self.action = action
    }
}

private final class FakeTimers {
    private(set) var all: [FakeTimer] = []
    var active: [FakeTimer] { all.filter { !$0.isCancelled } }

    func schedule(_ delay: TimeInterval, _ action: @escaping () -> ()) -> () -> () {
        let timer = FakeTimer(delay: delay, action: action)
        all.append(timer)
        return { timer.isCancelled = true }
    }

    func fireActive() {
        for timer in active {
            timer.isCancelled = true // A one-shot timer fires once
            timer.action()
        }
    }
}
