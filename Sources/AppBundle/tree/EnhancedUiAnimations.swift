import AppKit
import Common

/// Some apps animate the moves of their windows while AXEnhancedUserInterface is on, so it's switched off for a move.
/// Some undocumented magic. References: https://github.com/koekeishiya/yabai/commit/3fe4c77b001e1a4f613c26f01ea68c0f09327f3a
///                                      https://github.com/rxhanson/Rectangle/pull/285
///
/// Some apps take long to switch it back on (e.g. Outlook, 80-140 ms), and they don't answer meanwhile. So it's switched
/// back on only once the app's windows haven't moved for a while, rather than after every move, e.g. of every window of
/// the app in a workspace switch. Used on the app's thread
final class EnhancedUiAnimations {
    static let restoreDelay: TimeInterval = 0.35
    /// A move this soon after AeroSpace switched it off doesn't ask the app whether it's still off, e.g. for every window
    /// of the app in a workspace switch. Asking takes a while for some apps
    static let recentDisableWindow: Duration = .milliseconds(100)

    /// AeroSpace switched it off, and it's yet to be switched back on
    private var needsRestore = false
    /// Tells a restore that is due from one that was cancelled meanwhile
    private var generation: UInt64 = 0
    private var cancelRestoreTimer: (() -> ())? = nil
    /// When the app last told that it's off, after AeroSpace switched it off. Nil if it's not off
    private var lastDisabledAt: ContinuousClock.Instant? = nil
    private let scheduleTimer: OneShotTimerScheduler
    private let now: () -> ContinuousClock.Instant

    init(scheduleTimer: @escaping OneShotTimerScheduler = scheduleOnCurrentRunLoop, now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.scheduleTimer = scheduleTimer
        self.now = now
    }

    /// Switches it back on a while after `body`, unless another move comes meanwhile
    func withAnimationsDisabled<T>(_ app: some AxFrameElement, _ job: RunLoopJob, _ body: () throws -> T) throws -> T {
        disable(app)
        defer { scheduleRestore(app) }
        try job.checkCancellation()
        return try body()
    }

    /// Switches it back on right after `body`: there's no later for a timer
    func withAnimationsDisabledForTermination<T>(_ app: some AxFrameElement, _ body: () throws -> T) rethrows -> T {
        disable(app, mayTrustRecentDisable: false)
        defer { restoreNow(app) }
        return try body()
    }

    func restoreNow(_ app: some AxFrameElement) {
        cancelRestore()
        if needsRestore {
            needsRestore = false
            lastDisabledAt = nil
            app.set(Ax.enhancedUserInterfaceAttr, true)
        }
    }

    /// The app is gone. There's nothing to switch back on
    func cancelRestore() {
        cancelRestoreTimer?()
        cancelRestoreTimer = nil
        generation &+= 1
    }

    private func disable(_ app: some AxFrameElement, mayTrustRecentDisable: Bool = true) {
        cancelRestore()
        let now = self.now()
        if mayTrustRecentDisable, needsRestore, let lastDisabledAt, now - lastDisabledAt < Self.recentDisableWindow { return }
        // It's still off after a recent move, unless something else switched it on meanwhile
        if app.getIndividual(Ax.enhancedUserInterfaceAttr) == true {
            app.set(Ax.enhancedUserInterfaceAttr, false)
            needsRestore = true
        }
        lastDisabledAt = needsRestore ? now : nil
    }

    private func scheduleRestore(_ app: some AxFrameElement) {
        guard needsRestore else { return }
        cancelRestore()
        let generation = generation
        cancelRestoreTimer = scheduleTimer(Self.restoreDelay) { [weak self] in
            guard let self, self.generation == generation else { return }
            cancelRestoreTimer = nil
            if needsRestore {
                needsRestore = false
                lastDisabledAt = nil
                app.set(Ax.enhancedUserInterfaceAttr, true)
            }
        }
    }
}

/// Calls the action once, after the delay, unless the returned function is called before
typealias OneShotTimerScheduler = (_ delay: TimeInterval, _ action: @escaping () -> ()) -> () -> ()

/// The action is called on the current thread, which must run its run loop
func scheduleOnCurrentRunLoop(_ delay: TimeInterval, _ action: @escaping () -> ()) -> () -> () {
    let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + delay, 0, 0, 0) { _ in action() }
    CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .commonModes)
    return { CFRunLoopTimerInvalidate(timer) }
}
