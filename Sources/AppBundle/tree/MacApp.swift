import AppKit
import Common
import os

// Potential alternative implementation
// https://github.com/swiftlang/swift-evolution/blob/main/proposals/0392-custom-actor-executors.md
// (only available since #macos14)
final class MacApp: AbstractApp {
    /*conforms*/ let pid: Int32
    /*conforms*/ let rawAppBundleId: String?
    let appId: KnownBundleId?
    let nsApp: NSRunningApplication
    private let axApp: ThreadGuardedValue<AXUIElement>
    private let animations: ThreadGuardedValue<EnhancedUiAnimations> = .init(EnhancedUiAnimations())
    private let appAxSubscriptions: ThreadGuardedValue<[AxSubscription]> // keep subscriptions in memory
    private let windows: ThreadGuardedValue<[UInt32: AxWindow]> = .init([:])
    private var windowsCount = 0
    var lastFocusedNativeWindowOpaqueId: OpaqueWindowId? = nil
    private var thread: Thread?
    private var setFrameJobs: [OpaqueWindowId: RunLoopJob] = [:]
    /// The frames of the jobs in setFrameJobs. See: setAxFrame
    private var frames: [OpaqueWindowId: FrameState] = [:]
    // Never pruned: while the screen is locked, AX reports windows as gone, and closedWindowsCache matches
    // the windows re-detected after unlock by their OpaqueWindowId
    // todo: start prunning after we get rid of closedWindowsCache
    private var windowIdMapping = BiDictionary<OpaqueWindowId, UInt32>()
    @MainActor private static var focusJob: RunLoopJob? = nil
    @MainActor private static var focusJobWindowId: OpaqueWindowId?
    /// Raises the incoming focused window before outgoing windows hide. See: raiseWithoutActivating
    private var preHideRaiseJob: RunLoopJob? = nil
    /// Tracks AX refresh timeouts and in-flight probes so a hung background app doesn't stall every subsequent refresh
    private let axRefreshBackoff = OSAllocatedUnfairLock(initialState: AxRefreshBackoff())
    /// A frame job of some app set the frame or ended. Signalled right from the app's thread. See: waitForFrames
    private static let frameJobsChanged = AwaitableSignal()

    @MainActor func shouldSkipBackgroundAxProbe(now: ContinuousClock.Instant = .now) -> Bool {
        if nsApp.isActive { return false }
        return axRefreshBackoff.withLock { $0.shouldSkipBackgroundProbe(now: now) }
    }

    @MainActor func resetAxRefreshBackoff() {
        axRefreshBackoff.withLock { $0.resetBackoff() }
    }

    /// Asking for the name is a call to another process, and the tray asks for the name of every window on every refresh.
    /// An app that is still starting up can have no name yet, so it's asked again until it has one
    private var cachedName: String?
    /*conforms*/ var name: String? {
        if let cachedName { return cachedName }
        let name = nsApp.localizedName
        if name?.isEmpty == false { cachedName = name }
        return name
    }
    /*conforms*/ var execPath: String? { nsApp.executableURL?.path }
    /*conforms*/ var bundlePath: String? { nsApp.bundleURL?.path }

    @MainActor private var optimisticHidden: (value: Bool, expiresAt: ContinuousClock.Instant)? = nil
    @MainActor private var pendingHideUntil: ContinuousClock.Instant?

    @MainActor func consumePendingHide() -> Bool {
        defer { pendingHideUntil = nil }
        return pendingHideUntil.map { .now < $0 } ?? false
    }

    @MainActor var isAppHidden: Bool {
        if let optimisticHidden, ContinuousClock.now < optimisticHidden.expiresAt {
            return optimisticHidden.value
        }
        optimisticHidden = nil
        return nsApp.isHidden
    }

    @MainActor var hasActiveOptimisticHiddenTrue: Bool {
        if let optimisticHidden, ContinuousClock.now < optimisticHidden.expiresAt {
            return optimisticHidden.value
        }
        return false
    }

    /// NSRunningApplication.isHidden lags behind hide()/unhide() until LaunchServices updates it. Keep an optimistic
    /// value briefly so synchronous checks in the same session see the transition immediately
    @MainActor func setOptimisticHidden(_ hidden: Bool, ttl: Duration = .milliseconds(500)) {
        optimisticHidden = (hidden, ContinuousClock.now + ttl)
    }

    /// Note: on modern macOS, `NSRunningApplication.hide()` and `.unhide()` return `false` when called from a background
    /// accessory app even though macOS still performs the hide/unhide and emits the workspace notification. Do not treat
    /// that return value as failure.
    @MainActor @discardableResult func hideApp() -> Bool {
        guard !nsApp.isTerminated else { return false }
        setOptimisticHidden(true)
        pendingHideUntil = optimisticHidden?.expiresAt
        // macOS can remove the app's windows before the main actor receives the hide notification.
        FocusedWindowBorder.shared.willHideApp(pid)
        _ = nsApp.hide()
        return true
    }

    @MainActor @discardableResult func unhideApp() -> Bool {
        guard !nsApp.isTerminated else { return false }
        setOptimisticHidden(false)
        _ = nsApp.unhide()
        return true
    }

    // todo think if it's possible to integrate this global mutable state to https://github.com/nikitabobko/AeroSpace/issues/1215
    //      and make deinitialization automatic in deinit
    @MainActor static var allAppsMap: [pid_t: MacApp] = [:]
    /// Listing the running apps is cheap, but the first look at each of them takes a call to another process: 10-15 ms
    /// for all of them, on every refresh. So only the apps that launched since are looked at, and all of them only a while
    /// after the last time, e.g. for an app that became a regular one. An activated app is registered right away anyway.
    /// See: getNativeFocusedWindow
    @MainActor private static var runningAppsChanges = RunningAppsChangeLog<NSRunningApplication>()
    @MainActor private static var runningAppsListedAt: TimeInterval = -.infinity
    @MainActor private static var runningAppsObservation: NSKeyValueObservation? = nil
    @MainActor private static var knownNonRegularPids = NonRegularPids()
    @MainActor private static var wipPids: [pid_t: AwaitableOneTimeBroadcastLatch] = [:]

    private init(
        _ nsApp: NSRunningApplication,
        _ axApp: AXUIElement,
        _ axSubscriptions: [AxSubscription],
        _ thread: Thread,
    ) {
        self.nsApp = nsApp
        self.axApp = .init(axApp)
        self.pid = nsApp.processIdentifier
        self.rawAppBundleId = nsApp.bundleIdentifier
        self.appId = nsApp.bundleIdentifier.flatMap { KnownBundleId.init(rawValue: $0) }
        self.cachedName = nsApp.localizedName?.takeIf { !$0.isEmpty }
        assert(!axSubscriptions.isEmpty)
        self.appAxSubscriptions = .init(axSubscriptions)
        self.thread = thread
    }

    @MainActor @discardableResult static func getOrRegister(_ nsApp: NSRunningApplication) async throws -> MacApp? {
        // Don't perceive any of the lock screen windows as real windows
        // Otherwise, false positive ax notifications might trigger that lead to gcWindows
        if nsApp.bundleIdentifier == lockScreenAppBundleId { return nil }
        let pid = nsApp.processIdentifier
        // AX requests crash if you send them to yourself
        if pid == myPid { return nil }

        if let existing = allAppsMap[pid] { return existing }
        try checkCancellation(.cancellable)
        if let wip = wipPids[pid] {
            try await wip.await(.cancellable)
            return allAppsMap[pid]
        }
        let wip = AwaitableOneTimeBroadcastLatch()
        wipPids[pid] = wip

        let thread = Thread {
            $axTaskLocalAppThreadToken.withValue(AxAppThreadToken(pid: pid, idForDebug: nsApp.idForDebug)) {
                let axApp = AXUIElementCreateApplication(nsApp.processIdentifier)
                let handlers: HandlerToNotifKeyMapping = unsafe [
                    (refreshObs, [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification]),
                ]
                let job = RunLoopJob(.cancellable)
                let subscriptions = (try? unsafe AxSubscription.bulkSubscribe(nsApp, axApp, job, handlers)) ?? []
                let isGood = !subscriptions.isEmpty
                let app = isGood ? MacApp(nsApp, axApp, subscriptions, Thread.current) : nil

                let appAxSubscriptionsThreadGuarded = app?.appAxSubscriptions
                let windowsThreadGuarded = app?.windows
                let animationsThreadGuarded = app?.animations
                let axAppThreadGuarded = app?.axApp

                Task.startUnstructured { @MainActor in
                    allAppsMap[pid] = app
                    wipPids[pid] = nil
                    await wip.signalToAll()
                }
                if isGood {
                    CFRunLoopRun()

                    // Destroy AX objects in reverse order of their creation
                    appAxSubscriptionsThreadGuarded?.destroy()
                    windowsThreadGuarded?.destroy()
                    animationsThreadGuarded?.destroy()
                    axAppThreadGuarded?.destroy()
                }
            }
        }
        thread.name = "AxAppThread \(nsApp.idForDebug)"
        thread.qualityOfService = .userInteractive
        thread.start()

        try await wip.await(.cancellable)
        return allAppsMap[pid]
    }

    func nativeWindowId(of windowId: OpaqueWindowId) -> UInt32? { windowIdMapping.forward[windowId] }

    func opaqueWindowId(of nativeWindowId: UInt32) -> OpaqueWindowId? { windowIdMapping.backward[nativeWindowId] }

    @MainActor private func getOrRegisterOpaqueWindowId(_ nativeWindowId: UInt32) -> OpaqueWindowId {
        if let existing = windowIdMapping.backward[nativeWindowId] { return existing }
        let windowId = OpaqueWindowId.nextUniqId()
        windowIdMapping.put(windowId, nativeWindowId)
        return windowId
    }

    func closeAndUnregisterAxWindow(_ windowId: OpaqueWindowId) {
        if serverArgs.isReadOnly { return }
        cancelFrameJob(windowId)
        guard let nativeWindowId = windowIdMapping.forward[windowId] else { return }
        _ = withWindowAsync(windowId, .cancellable) { [windows] window, job in
            guard let closeButton = window.getIndividual(Ax.closeButtonAttr) else { return }
            if AXUIElementPerformAction(closeButton.cast, kAXPressAction as CFString) == .success {
                windows.threadGuarded.removeValue(forKey: nativeWindowId)
            }
        }
    }

    func getAxSize(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> CGSize? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.sizeAttr)
        }
    }

    /// Asks the app. NSRunningApplication.isHidden changes a moment after the app is hidden or shown, so the refresh that
    /// the change starts would still see the old value
    func isHidden(_ cm: CancellationMode) async throws -> Bool {
        let isHidden = try await thread?.runInLoop(cm) { [axApp] _ in
            axApp.threadGuarded.getIndividual(Ax.isHiddenAttr)
        }
        return isHidden ?? nsApp.isHidden
    }

    // todo merge together with detectNewWindows
    func getFocusedWindow(_ cm: CancellationMode) async throws -> Window? {
        let sample = focusedBorderAppState.beginFocusSample()
        let result = try await thread?.runInLoop(cm) { [nsApp, axApp, windows] job -> AxQueryResult<UInt32?> in
            switch axApp.threadGuarded.focusedWindowResult() {
                case .value(let focused?):
                    guard let id = try windows.threadGuarded.getOrRegisterAxWindow(windowId: focused.windowId, focused.ax, nsApp, job)?.windowId else { return .unavailable }
                    return .value(id)
                case .value(nil): return .value(nil)
                case .timedOut:
                    return .timedOut
                case .unavailable:
                    return .unavailable
            }
        }
        if case .value(let nativeId) = result, !Task.isCancelled {
            focusedBorderAppState.recordFocusSample(sample, pid: pid, windowId: nativeId.map(getOrRegisterOpaqueWindowId))
        }
        switch result {
            case .value(let nativeWindowId?):
                return try await MacWindow.getOrRegister(windowId: getOrRegisterOpaqueWindowId(nativeWindowId), macApp: self)
            case .timedOut:
                return topmostManagedWindowFromWindowServer(forPid: pid)
            case .value(nil), .unavailable, nil:
                return nil
        }
    }

    @MainActor static func cancelNativeFocus(of windowId: OpaqueWindowId) {
        if focusJobWindowId == windowId { focusJob?.cancel() }
    }

    @MainActor func nativeFocus(_ windowId: OpaqueWindowId) {
        if serverArgs.isReadOnly { return }
        MacApp.focusJob?.cancel()
        recordActivationByAeroSpace(pid, windowId: lastFocusedNativeWindowOpaqueId == windowId ? nil : windowId)
        // Performance optimization. If possible avoid doing AX requests
        // (important for apps which are slow at responding even such basic AX requests. E.g. Godot)
        // Beware of the macOS bug: https://github.com/nikitabobko/AeroSpace/issues/101
        if (!NSScreen.screensHaveSeparateSpaces || globalUnsortedMonitorInfos.count == 1) &&
            (lastFocusedNativeWindowOpaqueId == windowId || windowsCount == 1)
        {
            nsApp.activateIgnoringOtherApps()
        } else {
            MacApp.focusJobWindowId = windowId
            MacApp.focusJob = withWindowAsync(windowId, .cancellable) { [nsApp] window, job in
                try job.checkCancellation()
                // Raise firstly to make sure that by the time we activate the app, the window would be already on top
                window.set(Ax.isMainAttr, true)
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                try job.checkCancellation()
                nsApp.activateIgnoringOtherApps()
            }
        }
    }

    /// Activates the app right away. A native focus that is yet to run would override it otherwise
    @MainActor static func activateNow(_ nsApp: NSRunningApplication) {
        focusJob?.cancel()
        recordActivationByAeroSpace(nsApp.processIdentifier)
        nsApp.activateIgnoringOtherApps()
    }

    /// Reopens a running app that currently has no managed windows, like clicking its Dock icon.
    /// Plain `NSRunningApplication.activate` only brings the process to the front without sending
    /// `kAEReopenApplication` (`applicationShouldHandleReopen:`), so windowless apps stay windowless
    @MainActor static func reopenOrActivateNow(_ nsApp: NSRunningApplication) {
        guard let target = resolveWindowlessAppReopenTarget(
            isTerminated: nsApp.isTerminated,
            bundleURL: nsApp.bundleURL,
            bundleIdentifier: nsApp.bundleIdentifier,
        ) else { return }
        let pid = nsApp.processIdentifier
        allAppsMap[pid]?.resetAxRefreshBackoff()
        switch target {
            case .openBundle(let url):
                focusJob?.cancel()
                recordActivationByAeroSpace(pid)
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
                    guard error != nil else { return }
                    Task.startUnstructured { @MainActor in
                        if let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated {
                            MacApp.activateNow(running)
                        }
                    }
                }
            case .activate:
                activateNow(nsApp)
        }
    }

    /// Raises the window above other inactive apps' windows without activating its app, so the outgoing app isn't
    /// deactivated before its hide is queued. Runs on the app's serial AX thread right after any queued frame change
    /// and signals `frameJobsChanged` when done
    @MainActor func raiseWithoutActivating(_ windowId: OpaqueWindowId) -> (job: RunLoopJob, completion: FrameCompletion)? {
        if serverArgs.isReadOnly { return nil }
        preHideRaiseJob?.cancel()
        let setMain = windowsCount > 1
        let completion = FrameCompletion()
        let job = withWindowAsync(windowId, .cancellable) { window, job in
            try job.checkCancellation()
            if setMain { window.set(Ax.isMainAttr, true) }
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            completion.markApplied(at: .now)
            MacApp.frameJobsChanged.signal()
        }
        preHideRaiseJob = job
        return job.isCancelled ? nil : (job, completion)
    }

    /// Raises the window above background windows (e.g. a kept-live window on an invisible workspace) without
    /// activating its app or cancelling `preHideRaiseJob`
    @MainActor func raiseInBackground(_ windowId: OpaqueWindowId) -> (job: RunLoopJob, completion: FrameCompletion)? {
        if serverArgs.isReadOnly { return nil }
        let completion = FrameCompletion()
        let job = withWindowAsync(windowId, .cancellable) { window, job in
            try job.checkCancellation()
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            completion.markApplied(at: .now)
            MacApp.frameJobsChanged.signal()
        }
        return job.isCancelled ? nil : (job, completion)
    }

    /// Every layout asks for the frame of every window, but asking an app is slow. Some apps (e.g. Outlook) also take a lot
    /// of time to switch their animations off and on around it. So the frame is set only if it's not the one asked for
    /// last time, the app failed to set that one, or the window was moved since. See: windowFrameChanged
    ///
    /// `isCornerHide`: the window is hidden in the corner, where macOS can keep it from going exactly where it's asked to.
    /// `previousRect`: where the window is before the change, if it's known. See: FrameState
    /// `floatingResize`: source of the starting frame for a keyboard resize. Both sources help
    /// identify intermediate frames; only a live WindowServer match can eliminate an AX write.
    func setAxFrame(
        _ windowId: OpaqueWindowId, _ topLeft: Point?, _ size: CGSize?, isCornerHide: Bool = false,
        previousRect: Rect? = nil, floatingResize: ResizeFrameSource? = nil,
    ) {
        let frame = RequestedFrame(topLeft: topLeft, size: size)
        if hasFrame(windowId, frame) { return }
        // Unless a job of another kind, e.g. for native fullscreen, replaced the last frame job
        let prevState = frames[windowId].flatMap { setFrameJobs[windowId] === $0.job ? $0 : nil }
        let prevRect = previousRect ?? prevState?.settled ?? prevState?.previousRect
        let monitorVisibleRectForPoint: (Point) -> Rect = { $0.monitorApproximation.visibleRect }
        // Conservative bounds of where the window can be now, without asking the app. See: FrameState.currentEnvelope
        let envelope = frameEnvelopeForResize(previous: prevState, verified: floatingResize == .windowServer ? previousRect : nil,
                                              monitorVisibleRectForPoint: monitorVisibleRectForPoint)
        let sizeMatch = size.map { sizeMatchStatus(envelope: envelope, target: $0) } ?? .differs
        let setOrder: FrameSetOrder = if let topLeft, let size {
            frameSetOrder(
                envelope: envelope,
                targetTopLeft: topLeft,
                targetSize: size,
                monitorVisibleRectForPoint: monitorVisibleRectForPoint,
            )
        } else {
            .sizePositionSize
        }
        cancelFrameJob(windowId)
        guard windowIdMapping.forward[windowId] != nil else { return }
        let verifySizeAfterMove = shouldVerifySizeAfterMove(
            monitorsCount: globalUnsortedMonitorInfos.count,
            previousRect: prevRect,
            targetTopLeft: topLeft,
            monitorRectForPoint: { $0.monitorApproximation.rect },
        )
        let completion = FrameCompletion()
        let job = withWindowAsync(windowId, .cancellable) { [axApp, animations] window, job in
            try animations.threadGuarded.withAnimationsDisabled(axApp.threadGuarded, job) {
                // A failed job is cancelled, so that the frame is set again next time
                let isSuccess = try setFrame(window, topLeft, size, job, verifySizeAfterMove: verifySizeAfterMove, sizeMatch: sizeMatch, setOrder: setOrder)
                if !isSuccess { job.cancel() }
                // Reported right from the app's thread, before the animations are switched back on, which takes a while
                // for some apps (e.g. Teams). The window server is asked where the window ended up only once it's
                // needed: it commits the move a moment later. See: FrameState.checked
                completion.markApplied(at: .now)
                MacApp.frameJobsChanged.signal()
            }
        }
        setFrameJobs[windowId] = job
        frames[windowId] = FrameState(
            requested: frame,
            isCornerHide: isCornerHide,
            isFloatingResize: floatingResize != nil,
            followsUnsettledResize: prevState?.isFloatingResize == true && prevState?.settled == nil,
            job: job,
            previousRect: prevRect,
            earlierRequestedRects: prevState?.unconfirmedRequestedRects ?? [],
            envelopeBefore: envelope,
            completion: completion,
        )
    }

    /// Cancels the job that sets the window's frame or its native state, if any
    private func cancelFrameJob(_ windowId: OpaqueWindowId) {
        guard let job = setFrameJobs.removeValue(forKey: windowId) else { return }
        job.cancel()
        MacApp.frameJobsChanged.signal()
    }

    /// The frame of the last job for the window, if it's a frame job that didn't fail. Other jobs, e.g. for native
    /// fullscreen, replace it
    private func currentFrame(_ windowId: OpaqueWindowId) -> FrameState? {
        guard let state = frames[windowId], setFrameJobs[windowId] === state.job, !state.job.isCancelled else { return nil }
        return state
    }

    /// Even a failed resize can require an AX size read and recentering. A newer request invalidates it.
    func latestFrameJob(_ windowId: OpaqueWindowId) -> RunLoopJob? { setFrameJobs[windowId] }

    func appliedFrameForResize(_ windowId: OpaqueWindowId) -> Rect? {
        guard let state = currentFrame(windowId), state.isApplied, state.isFloatingResize else { return nil }
        return state.settled ?? state.requestedRect
    }

    @MainActor func waitForResize(_ windowId: OpaqueWindowId) async {
        guard let state = currentFrame(windowId), !state.isApplied else { return }
        // The old AX size read waited behind these writes on the app thread. Instead wake up when
        // this specific job completes or is superseded. Retain the AX fallback if it doesn't signal.
        await Self.waitForFrames(of: [], alsoWaitingFor: [(state.job, state.completion)], timeout: .milliseconds(150))
    }

    /// The window has `frame`, or will have it once the app gets to it, unless something moves the window meanwhile
    private func hasFrame(_ windowId: OpaqueWindowId, _ frame: RequestedFrame) -> Bool {
        currentFrame(windowId)?.requested == frame
    }

    /// The frame asked for last is yet to be set
    func isFramePending(_ windowId: OpaqueWindowId) -> Bool {
        currentFrame(windowId).map { !$0.isApplied } ?? false
    }

    /// A job that changes the window's frame is yet to run
    func hasPendingFrameChange(_ windowId: OpaqueWindowId) -> Bool {
        isFrameChangePending(job: setFrameJobs[windowId], frame: frames[windowId])
    }

    /// Where the window server had the window after the frame that AeroSpace set last, if nothing moved it since
    func settledRect(_ windowId: OpaqueWindowId) -> Rect? {
        currentFrame(windowId)?.settled
    }

    func settledTileRect(_ windowId: OpaqueWindowId, for layout: Rect) -> Rect? {
        currentFrame(windowId)?.settledTileRect(for: layout)
    }

    func canConfirmBorder(_ windowId: OpaqueWindowId, rect: Rect, sampledAt: ContinuousClock.Instant) -> Bool {
        currentFrame(windowId)?.canConfirmBorder(rect: rect, sampledAt: sampledAt) ?? true
    }

    func frameAppliedAt(_ windowId: OpaqueWindowId) -> ContinuousClock.Instant? {
        currentFrame(windowId)?.appliedAt
    }

    /// A restore can fail even though AX reported success. Retry only the same request, never a pending job or a
    /// newer move. A frame check may already have discarded the failed request.
    func retryCornerRestore(_ windowId: OpaqueWindowId, frame: RequestedFrame, observed: Rect, sampledAt: ContinuousClock.Instant) {
        if hasPendingFrameChange(windowId) { return }
        if let state = frames[windowId], !state.canRetryRestore(frame, sampledAt: sampledAt) { return }
        forgetRequestedFrame(windowId)
        setAxFrame(windowId, frame.topLeft, frame.size, previousRect: observed)
    }

    /// Something may have moved the window without AeroSpace noticing, e.g. macOS while the displays changed. The next frame
    /// is set even if it's the one that was asked for last. A change that is still pending is kept
    func forgetRequestedFrame(_ windowId: OpaqueWindowId) {
        if hasPendingFrameChange(windowId) { return }
        dropFrameChangedBySomethingElse(windowId, frames: &frames, jobs: &setFrameJobs)
    }

    /// The window was moved or resized: by AeroSpace, the user, the app or macOS. Unless it's still where AeroSpace put
    /// it, or is about to be, the next layout sets its frame again
    @MainActor @discardableResult func windowFrameChanged(_ windowId: OpaqueWindowId) -> FrameChangeOutcome {
        guard currentFrame(windowId) != nil else { return .changed }
        // The window server isn't asked while the frame is being set: the job's result is what counts then. Checked once:
        // the app's thread can report the frame any moment
        guard let check = frameCheck(windowId) else { return .matchesOwnFrame }
        return windowFrameChanged(windowId, rect: check.nativeWindowId.flatMap(windowServerRect), check)
    }

    /// `rect`: where the window server had the window when it was asked, for `check`. The answer can come after the main
    /// actor did other work: another frame job or a reported move since then is left for its own check
    @MainActor private func windowFrameChanged(_ windowId: OpaqueWindowId, rect: Rect?, _ check: FrameCheck) -> FrameChangeOutcome {
        guard let state = currentFrame(windowId) else { return .changed }
        // A newer job sets the frame anyway
        guard state.job === check.job else { return .matchesOwnFrame }
        if var checked = state.checked(windowServerRect: rect) {
            if checked.checkGeneration == check.checkGeneration { checked.isCheckDeferred = false }
            frames[windowId] = checked
            return .matchesOwnFrame
        }
        dropFrameChangedBySomethingElse(windowId, frames: &frames, jobs: &setFrameJobs)
        return .changed
    }

    /// What to ask the window server about. Nil if there's nothing to ask: only a window whose frame AeroSpace set, and
    /// that the app reported done, takes asking. Read once: the app's thread can report the frame any moment
    @MainActor private func frameCheck(_ windowId: OpaqueWindowId) -> FrameCheck? {
        guard let state = currentFrame(windowId), state.isApplied else { return nil }
        return FrameCheck(job: state.job, checkGeneration: state.checkGeneration, nativeWindowId: windowIdMapping.forward[windowId])
    }

    /// Only a reported move or resize of a window whose frame AeroSpace set, and that the app reported done, takes asking
    /// the window server. See: windowFrameChanged
    @MainActor func needsWindowServerRectCheck(_ windowId: OpaqueWindowId) -> Bool {
        currentFrame(windowId)?.isApplied == true
    }

    /// A move or resize of the window was reported, and the window server is asked about it later, along with other
    /// windows. Until then, the size that it had isn't relied on. See: WindowFrameChangeChecks
    @MainActor func deferFrameCheck(_ windowId: OpaqueWindowId) {
        guard currentFrame(windowId) != nil else { return }
        frames[windowId]?.isCheckDeferred = true
        frames[windowId]?.checkGeneration &+= 1
    }

    /// Same as windowFrameChanged for every window, at the cost of one request to the window server, which the main actor
    /// doesn't wait for
    @MainActor static func windowFramesChangedAsync(_ windows: [(app: MacApp, windowId: OpaqueWindowId)]) async -> [FrameChangeOutcome] {
        let checks = windows.map { $0.app.frameCheck($0.windowId) }
        let rects = await fetchWindowServerRectsAsync(checks.compactMap { $0?.nativeWindowId })
        return zip(windows, checks).map { window, check in
            let (app, windowId) = window
            guard app.currentFrame(windowId) != nil else { return .changed }
            // The job is yet to set the frame: it sets it anyway
            guard let check else { return .matchesOwnFrame }
            return app.windowFrameChanged(windowId, rect: check.nativeWindowId.flatMap { rects[$0] }, check)
        }
    }

    /// In case a notification about a moved window was missed. See: windowFrameChanged
    @MainActor static func checkFramesOfAllWindows() async throws {
        // A job that is yet to report sets the frame anyway
        let checks: [(app: MacApp, windowId: OpaqueWindowId, check: FrameCheck)] = allAppsMap.values.flatMap { app in
            app.frames.keys.compactMap { windowId in app.frameCheck(windowId).map { (app, windowId, $0) } }
        }
        // One request for all the windows
        let rects = try await fetchWindowServerRectsAsync(checks.compactMap(\.check.nativeWindowId), .cancellable)
        try checkCancellation(.cancellable)
        for (app, windowId, check) in checks {
            if app.windowFrameChanged(windowId, rect: check.nativeWindowId.flatMap { rects[$0] }, check) == .changed,
               let window = Window.get(byId: windowId)
            {
                forgetFloatingFillChangedElsewhere(window)
            }
        }
    }

    /// `windows` are about to be shown in place of the ones that are about to be hidden. Waits until their apps set the
    /// frames asked for (and any pre-hide raise completes), but not longer than `timeout`. Otherwise, a fast app hides
    /// its windows before a slow one shows its own, and the desktop shows through for a moment.
    @MainActor static func waitForFrames(
        of windows: [MacWindow],
        alsoWaitingFor extras: [(job: RunLoopJob, completion: FrameCompletion)] = [],
        timeout: Duration,
    ) async {
        await frameJobsChanged.wait(
            until: {
                let extraPending = extras.contains { !$0.job.isCancelled && !$0.completion.isApplied }
                return !extraPending && !windows.contains { $0.macApp.isFramePending($0.windowId) }
            },
            timeout: timeout,
        )
    }

    func setAxFrameForTermination(_ windowId: OpaqueWindowId, _ topLeft: Point?, _ size: CGSize?) {
        cancelFrameJob(windowId)
        let semaphore = DispatchSemaphore(value: 0)
        let job = withWindowAsync(windowId, .nonCancellable) { [axApp, animations] window, job in
            try? animations.threadGuarded.withAnimationsDisabledForTermination(axApp.threadGuarded) {
                _ = try setFrame(window, topLeft, size, job)
            }
            semaphore.signal()
        }
        switch job.isCancelled {
            case true: return
            case false: semaphore.wait()
        }
    }

    /// Switches the animations back on in the apps where a restore is still due, e.g. for the windows that were closed
    /// right before. The timers that would do it never fire once AeroSpace quits
    @MainActor static func restoreAnimationsForTermination() {
        let group = DispatchGroup()
        for app in allAppsMap.values where !app.nsApp.isTerminated {
            guard let thread = app.thread else { continue }
            group.enter()
            thread.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { [axApp = app.axApp, animations = app.animations] _ in
                animations.threadGuarded.restoreNow(axApp.threadGuarded)
                group.leave()
            }
        }
        // An app that doesn't answer doesn't keep AeroSpace from quitting
        _ = group.wait(timeout: .now() + .milliseconds(200))
    }

    func getAxWindowsCount(_ cm: CancellationMode) async throws -> Int? {
        try await thread?.runInLoop(cm) { [axApp] job in
            axApp.threadGuarded.getIndividual(Ax.windowsAttr)?.count
        }
    }

    func getAxRect(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> Rect? {
        try await withWindow(windowId, cm) { window, _ in
            AppBundle::getAxRect(window: window)
        }
    }

    func getAxRectForTermination(_ windowId: OpaqueWindowId) -> Rect? {
        let future = CompletableFuture<Rect?>()
        let job = withWindowAsync(windowId, .nonCancellable) { window, _ in
            future.complete(AppBundle::getAxRect(window: window))
        }
        return switch job.isCancelled {
            case true: nil
            case false: future.blockingGet()
        }
    }

    func isWindowHeuristic(_ windowId: OpaqueWindowId, _ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> Bool {
        return try await withWindow(windowId, cm) { [nsApp, axApp, appId] window, job in
            window.isWindowHeuristic(axApp: axApp.threadGuarded, appId, nsApp.activationPolicy, windowLevel)
        } == true
    }

    func getAxUiElementWindowType(_ windowId: OpaqueWindowId, _ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> AxUiElementWindowType {
        return try await withWindow(windowId, cm) { [nsApp, axApp, appId] window, job in
            window.getWindowType(axApp: axApp.threadGuarded, appId, nsApp.activationPolicy, windowLevel)
        } ?? .window
    }

    func isDialogHeuristic(_ windowId: OpaqueWindowId, _ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> Bool {
        try await withWindow(windowId, cm) { [appId] window, job in
            window.isDialogHeuristic(appId, windowLevel)
        } == true
    }

    func setNativeFullscreen(_ windowId: OpaqueWindowId, _ value: Bool) {
        cancelFrameJob(windowId)
        setFrameJobs[windowId] = withWindowAsync(windowId, .cancellable) { window, job in
            window.set(Ax.isFullscreenAttr, value)
        }
    }

    func setNativeMinimized(_ windowId: OpaqueWindowId, _ value: Bool) {
        cancelFrameJob(windowId)
        setFrameJobs[windowId] = withWindowAsync(windowId, .cancellable) { window, job in
            window.set(Ax.minimizedAttr, value)
        }
    }

    func dumpWindowAxInfo(windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> [String: Json] {
        try await withWindow(windowId, cm) { window, job in
            dumpAxRecursive(window, .window)
        } ?? [:]
    }

    func dumpAppAxInfo(_ cm: CancellationMode) async throws -> [String: Json] {
        try await thread?.runInLoop(cm) { [axApp] job in
            dumpAxRecursive(axApp.threadGuarded, .app)
        } ?? [:]
    }

    func getAxTitle(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> String? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.titleAttr)
        }
    }

    func isMacosNativeFullscreen(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> Bool? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.isFullscreenAttr)
        }
    }

    func isMacosNativeMinimized(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> Bool? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.minimizedAttr)
        }
    }

    func getMacosWindowNativeState(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> MacosWindowNativeState? {
        try await withWindow(windowId, cm) { window, job in
            guard let (isFullscreen, isMinimized) = window.getMultipleResult(Ax.isFullscreenAttr, Ax.minimizedAttr) else {
                return nil
            }
            if isFullscreen == true { return .nativeFullscreen }
            if isMinimized == true { return .nativeMinimized }
            return .normal
        }
    }

    @MainActor func getWindowLevel(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> MacOsWindowLevel? {
        guard let nativeWindowId = windowIdMapping.forward[windowId] else { return nil }
        return try await AppBundle::getWindowLevel(forNativeId: nativeWindowId, cm)
    }

    @MainActor static func refreshAllAndGetAliveWindowIds(
        isScreenLocked: Bool,
    ) async throws -> [MacApp: [OpaqueWindowId: WindowLifeStatus]] {
        for app in MacApp.allAppsMap.values { // gc dead apps
            try checkCancellation(.cancellable)
            if app.nsApp.isTerminated {
                await app.destroy()
            }
        }
        return try await withThrowingTaskGroup(
            of: (MainActorRef<MacApp>, [OpaqueWindowId: WindowLifeStatus]).self,
            returning: [MacApp: [OpaqueWindowId: WindowLifeStatus]].self,
        ) { group in
            var refreshedPids: Set<pid_t> = []
            @MainActor func refreshTheApp(_ app: MacApp) {
                if !refreshedPids.insert(app.pid).inserted { return }
                group.addTask { @Sendable @MainActor in
                    return (MainActorRef.init(app), try await app.refreshAndGetAliveWindowIds(isScreenLocked: isScreenLocked))
                }
            }
            for app in MacApp.allAppsMap.values {
                refreshTheApp(app)
            }
            // Register new apps
            observeRunningApps()
            let now = ProcessInfo.processInfo.systemUptime
            let generation = runningAppsChanges.generation
            let isFullRescan = now - runningAppsListedAt > 10
            @MainActor func registerIfRegular(_ nsApp: NSRunningApplication) async throws {
                try checkCancellation(.cancellable)
                guard nsApp.activationPolicy == .regular else {
                    knownNonRegularPids.insert(nsApp.processIdentifier)
                    return
                }
                if let app = try await MacApp.getOrRegister(nsApp) {
                    refreshTheApp(app)
                }
            }
            switch runningAppsChanges.pendingWork(isFullRescan: isFullRescan) {
                case .upToDate:
                    break
                case .listAll:
                    let runningApps = NSWorkspace.shared.runningApplications
                    let pidsToCheck = knownNonRegularPids.pidsToCheck(
                        running: runningApps.map(\.processIdentifier),
                        registered: Set(allAppsMap.keys),
                        isFullRescan: isFullRescan,
                    )
                    for nsApp in runningApps where pidsToCheck.contains(nsApp.processIdentifier) {
                        try await registerIfRegular(nsApp)
                    }
                    runningAppsChanges.markDone(upTo: generation)
                    runningAppsListedAt = now
                    // In case a notification was missed
                    if isFullRescan { seedFocusedBorderAppState() }
                case .apply(let launched, let quit):
                    knownNonRegularPids.remove(quit)
                    for nsApp in launched where !nsApp.isTerminated && allAppsMap[nsApp.processIdentifier] == nil {
                        try await registerIfRegular(nsApp)
                    }
                    runningAppsChanges.markDone(upTo: generation)
            }
            // The apps that were registered meanwhile
            // "About this Mac" window, TouchID, and a lot of other utility windows
            // We don't monitor them actively as we do for regular apps, but if a window of one of those utility
            // apps got focused it will end up in allAppsMap
            for app in MacApp.allAppsMap.values {
                refreshTheApp(app)
            }
            var result: [MacApp: [OpaqueWindowId: WindowLifeStatus]] = [:]
            for try await (macAppRef, windowIds) in group {
                result[macAppRef.value] = windowIds
            }
            return result
        }
    }

    /// macOS tells about the apps that launched or quit right on the main thread. See: runningAppsChanges
    @MainActor private static func observeRunningApps() {
        if runningAppsObservation != nil { return }
        runningAppsObservation = NSWorkspace.shared.observe(\.runningApplications, options: [.old, .new]) { _, change in
            let runningAppsChange: RunningAppsChange<NSRunningApplication> = switch change.kind {
                case .insertion: .launched(change.newValue ?? [])
                case .removal: .quit((change.oldValue ?? []).map(\.processIdentifier))
                default: .unknown
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated { runningAppsChanges.record(runningAppsChange) }
            } else {
                Task.startUnstructured { @MainActor in runningAppsChanges.record(runningAppsChange) }
            }
        }
    }

    @MainActor private func refreshAndGetAliveWindowIds(isScreenLocked: Bool) async throws -> [OpaqueWindowId: WindowLifeStatus] {
        if nsApp.isTerminated {
            await destroy()
            return [:]
        }
        guard let thread else { return [:] }
        if shouldSkipBackgroundAxProbe() {
            var preserved = lifeStatusesOfLastRefresh
            if !isScreenLocked && !preserved.isEmpty {
                let knownByWindowServer = try await fetchWindowServerKnownWindowIdsAsync(Array(preserved.keys), ownerPid: pid, .cancellable)
                try checkCancellation(.cancellable)
                preserved = preserved.filter { knownByWindowServer.contains($0.key) }
            }
            lifeStatusesOfLastRefresh = preserved
            fingerprintsOfLastRefresh = fingerprintsOfLastRefresh.filter { preserved[$0.key] != nil }
            windowsCount = preserved.count
            return finalizeAliveWindowIds(preserved)
        }
        let probeResult = try await thread
            .runInLoop(.cancellable) { [nsApp, windows, axApp, bgTabsScheduledForPrune, axRefreshBackoff, pid] (job) -> RefreshProbeResult in
                var probeOutcome: AxRefreshProbeOutcome = .cancelled
                axRefreshBackoff.withLock { $0.beginProbe() }
                defer {
                    let now = ContinuousClock.now
                    let finalOutcome = probeOutcome
                    axRefreshBackoff.withLock {
                        switch finalOutcome {
                            case .succeeded: $0.endProbeSucceeded()
                            case .timedOut: $0.endProbeTimedOut(now: now)
                            case .cancelled: $0.endProbeCancelled()
                        }
                    }
                }
                var aliveOrInvisible: [UInt32: AxWindow] = windows.threadGuarded.filter { !bgTabsScheduledForPrune.contains($0.key) }
                let axWindows: [WindowIdAndAxUiElement]
                switch axApp.threadGuarded.getIndividualResult(Ax.windowsAttr) {
                    case .value(let list):
                        axWindows = list
                    case .timedOut:
                        if nsApp.isTerminated {
                            probeOutcome = .succeeded
                            windows.threadGuarded = [:]
                            return .completed([:], [:])
                        }
                        probeOutcome = .timedOut
                        if !isScreenLocked && !aliveOrInvisible.isEmpty {
                            let knownByWindowServer = windowServerKnownWindowIds(Array(aliveOrInvisible.keys), ownerPid: pid)
                            aliveOrInvisible = aliveOrInvisible.filter { knownByWindowServer.contains($0.key) }
                        }
                        windows.threadGuarded = aliveOrInvisible
                        return .timedOut(remainingWindowIds: Array(aliveOrInvisible.keys))
                    case .unavailable:
                        axWindows = []
                }
                var aliveWindowIds: Set<UInt32> = []
                for (id, window) in axWindows {
                    try job.checkCancellation()
                    try aliveOrInvisible.getOrRegisterAxWindow(windowId: id, window, nsApp, job)
                    aliveWindowIds.insert(id)
                }
                var timedOutCheckingInvisible = false
                // Second line of defence against lock screen. See the first line of defence: closedWindowsCache
                // Second and third lines of defence are technically needed only to avoid potential flickering
                if !isScreenLocked {
                    // The windows that the app listed are alive: only the others are asked for, one request each
                    let missingIds = aliveOrInvisible.keys.filter { !aliveWindowIds.contains($0) }
                    var windowServerIdsForTimedOut: Set<CGWindowID>? = nil
                    aliveOrInvisible = try aliveOrInvisible.filter { id, axWindow in
                        try job.checkCancellation()
                        if aliveWindowIds.contains(id) { return true }
                        switch axWindow.ax.containingNativeWindowIdResult() {
                            case .value: return true
                            case .unavailable: return false
                            case .timedOut:
                                if nsApp.isTerminated { return false }
                                timedOutCheckingInvisible = true
                                let known = windowServerIdsForTimedOut ?? windowServerKnownWindowIds(missingIds, ownerPid: pid)
                                windowServerIdsForTimedOut = known
                                return known.contains(id)
                        }
                    }
                }

                probeOutcome = timedOutCheckingInvisible ? .timedOut : .succeeded
                windows.threadGuarded = aliveOrInvisible
                return .completed(
                    aliveOrInvisible.keys.associate(with: { it in aliveWindowIds.contains(it) ? .alive : .invisible }),
                    aliveOrInvisible.mapValues(\.fingerprint),
                )
            }
        bgTabsScheduledForPrune = []
        switch probeResult {
            case .completed(var aliveOrInvisible, let fingerprints):
                windowsCount = aliveOrInvisible.count
                nonidempotentNativeTabSwapHeuristic(&aliveOrInvisible, fingerprints)
                return finalizeAliveWindowIds(aliveOrInvisible)
            case .timedOut(let remainingWindowIds):
                let preserved: [UInt32: WindowLifeStatus] = remainingWindowIds.associate(with: { id in
                    lifeStatusesOfLastRefresh[id] ?? .alive
                })
                lifeStatusesOfLastRefresh = preserved
                fingerprintsOfLastRefresh = fingerprintsOfLastRefresh.filter { preserved[$0.key] != nil }
                windowsCount = preserved.count
                return finalizeAliveWindowIds(preserved)
        }
    }

    @MainActor private func finalizeAliveWindowIds(_ aliveOrInvisible: [UInt32: WindowLifeStatus]) -> [OpaqueWindowId: WindowLifeStatus] {
        var aliveOrInvisibleMap: [OpaqueWindowId: WindowLifeStatus] = [:]
        for (id, lifeStatus) in aliveOrInvisible {
            aliveOrInvisibleMap[getOrRegisterOpaqueWindowId(id)] = lifeStatus
        }
        for windowId in setFrameJobs.keys {
            if !aliveOrInvisibleMap.keys.contains(windowId) {
                cancelFrameJob(windowId)
            }
        }
        frames = frames.filter { setFrameJobs[$0.key] === $0.value.job }
        return aliveOrInvisibleMap
    }

    private var bgTabsScheduledForPrune: Set<UInt32> = []
    private var lifeStatusesOfLastRefresh: [UInt32: WindowLifeStatus] = [:]
    private var fingerprintsOfLastRefresh: [UInt32: AxNativeTabGroupFingerprint] = [:]
    @MainActor private func nonidempotentNativeTabSwapHeuristic(
        _ aliveOrInvisible: inout [UInt32: WindowLifeStatus],
        _ fingerprints: [UInt32: AxNativeTabGroupFingerprint],
    ) {
        let noLongerAlive = lifeStatusesOfLastRefresh.filter { (id, lifeStatus) in lifeStatus == .alive && aliveOrInvisible[id] != .alive }
        let becameAlive = aliveOrInvisible.filter { (id, lifeStatus) in lifeStatus == .alive && lifeStatusesOfLastRefresh[id] != .alive }
        if let backgroundTabId = noLongerAlive.singleOrNil()?.key,
           let frontmostTabId = becameAlive.singleOrNil()?.key,
           let backgroundTabFingerprint = fingerprintsOfLastRefresh[backgroundTabId],
           backgroundTabFingerprint == fingerprints[frontmostTabId]
        {
            let tabGroupWindowId = getOrRegisterOpaqueWindowId(backgroundTabId)
            // The logical window survives a native tab change, but the old tab's visibility and AX notifications
            // describe a different WindowServer window. The new tab may replace one that was just destroyed.
            if let window = MacWindow.allWindowsMap[tabGroupWindowId] {
                window.invalidateVisibility()
                window.borderVisibility = .unverified
            }
            windowIdMapping.put(tabGroupWindowId, frontmostTabId)
            cancelFrameJob(tabGroupWindowId) // The frame was set for the other tab
            aliveOrInvisible[backgroundTabId] = nil
            bgTabsScheduledForPrune.insert(backgroundTabId)
        }

        lifeStatusesOfLastRefresh = aliveOrInvisible
        fingerprintsOfLastRefresh = fingerprints
    }

    private func destroy() async {
        _ = await Task.startUnstructured { @MainActor [pid] in _ = MacApp.allAppsMap.removeValue(forKey: pid) }.result
        for (_, job) in setFrameJobs {
            job.cancel()
        }
        setFrameJobs = [:]
        preHideRaiseJob?.cancel()
        preHideRaiseJob = nil
        MacApp.frameJobsChanged.signal()
        thread?.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { [nsApp, axApp, animations] job in
            // A pending restore would never come: the run loop stops
            if nsApp.isTerminated {
                animations.threadGuarded.cancelRestore()
            } else {
                animations.threadGuarded.restoreNow(axApp.threadGuarded)
            }
            CFRunLoopStop(CFRunLoopGetCurrent())
        }
        thread = nil // Disallow all future job submissions
    }

    private func withWindow<T>(
        _ windowId: OpaqueWindowId,
        _ cm: CancellationMode,
        _ body: @Sendable @escaping (AXUIElement, RunLoopJob) throws -> T?,
    ) async throws -> T? {
        guard let nativeWindowId = windowIdMapping.forward[windowId] else { return nil }
        return try await thread?.runInLoop(cm) { [windows] job in
            guard let window = windows.threadGuarded[nativeWindowId] else { return nil }
            return try body(window.ax, job)
        }
    }

    /// The job is cancelled if the window is gone or `body` throws. waitForFrames is told, in case it's a frame job
    private func withWindowAsync(_ windowId: OpaqueWindowId, _ cm: CancellationMode, _ body: @Sendable @escaping (AXUIElement, RunLoopJob) throws -> ()) -> RunLoopJob {
        guard let nativeWindowId = windowIdMapping.forward[windowId] else { return .cancelled }
        return thread?.runInLoopAsync(job: RunLoopJob(cm)) { [windows] job in
            do {
                guard let window = windows.threadGuarded[nativeWindowId] else { throw CancellationError() }
                try body(window.ax, job)
            } catch {
                job.cancel()
                MacApp.frameJobsChanged.signal()
            }
        } ?? .cancelled
    }
}

// periphery:ignore - Equatable
private struct AxNativeTabGroupFingerprint: Equatable, Sendable {
    var axSubrole: String
    var hasCloseButton: Bool
    var hasFullscreenButton: Bool
    var hasMinimizeButton: Bool
}

private final class AxWindow {
    let windowId: UInt32
    let ax: AXUIElement
    let fingerprint: AxNativeTabGroupFingerprint
    // periphery:ignore
    private let axSubscriptions: [AxSubscription] // keep subscriptions in memory

    private init(windowId: UInt32, _ ax: AXUIElement, _ fingerprint: AxNativeTabGroupFingerprint, _ axSubscriptions: [AxSubscription]) {
        self.windowId = windowId
        self.ax = ax
        self.fingerprint = fingerprint
        assert(!axSubscriptions.isEmpty)
        self.axSubscriptions = axSubscriptions
    }

    static func new(windowId: UInt32, _ ax: AXUIElement, _ nsApp: NSRunningApplication, _ job: RunLoopJob) throws -> AxWindow? {
        let handlers: HandlerToNotifKeyMapping = unsafe [
            (refreshObs, [kAXUIElementDestroyedNotification, kAXWindowDeminiaturizedNotification, kAXWindowMiniaturizedNotification]),
            (movedObs, [kAXMovedNotification]),
            (resizedObs, [kAXResizedNotification]),
        ]
        let subscriptions = try unsafe AxSubscription.bulkSubscribe(nsApp, ax, job, handlers, refcon: nativeWindowIdToAxRefcon(windowId))
        if subscriptions.isEmpty { return nil }
        let (subrole, closeButton, fullscreenButton, minimizeButton) = ax.getMultiple(
            Ax.subroleAttr,
            Ax.closeButtonAttr,
            Ax.fullscreenButtonAttr,
            Ax.minimizeButtonAttr,
        )
        let fingerprint = AxNativeTabGroupFingerprint(
            axSubrole: subrole ?? "",
            hasCloseButton: closeButton != nil,
            hasFullscreenButton: fullscreenButton != nil,
            hasMinimizeButton: minimizeButton != nil,
        )
        return AxWindow(windowId: windowId, ax, fingerprint, subscriptions)
    }
}

extension [UInt32: AxWindow] {
    @discardableResult fileprivate mutating func getOrRegisterAxWindow(
        windowId id: UInt32,
        _ axWindow: AXUIElement,
        _ nsApp: NSRunningApplication,
        _ job: RunLoopJob,
    ) throws -> AxWindow? {
        if let existing = self[id] { return existing }
        // Delay new window detection if mouse is down
        // It helps with apps that allow dragging their tabs out to create new windows
        // https://github.com/nikitabobko/AeroSpace/issues/1001
        if isLeftMouseButtonDown { return nil }

        if let window = try AxWindow.new(windowId: id, axWindow, nsApp, job) {
            self[id] = window
            return window
        } else {
            return nil
        }
    }
}

extension NSRunningApplication {
    func activateIgnoringOtherApps() {
        activate()
    }
}

private func getAxRect(window: AXUIElement) -> Rect? {
    let (topLeftCorner, size) = window.getMultiple(Ax.topLeftCornerAttr, Ax.sizeAttr)
    guard let topLeftCorner, let size else { return nil }
    return Rect(topLeftX: topLeftCorner.x, topLeftY: topLeftCorner.y, width: size.width, height: size.height)
}

/// The part of AX that setting a frame uses. Lets tests stand in for a window or its app
protocol AxFrameElement {
    func getIndividual<Attr: ReadableAttr>(_ attr: Attr) -> Attr.T?
    @discardableResult func set<Attr: WritableAttr>(_ attr: Attr, _ value: Attr.T) -> Bool
}

extension AXUIElement: AxFrameElement {}

/// Returns false if the app refused one of the changes
///
/// `verifySizeAfterMove`: whether a move can change the size. See: shouldVerifySizeAfterMove
/// `sizeMatch`: whether the window has the size already, if it's known without asking the app. See: sizeMatchStatus
/// `setOrder`: see frameSetOrder
func setFrame(
    _ window: some AxFrameElement,
    _ topLeft: Point?,
    _ size: CGSize?,
    _ job: RunLoopJob,
    verifySizeAfterMove: Bool = true,
    sizeMatch: SizeMatchStatus = .unknown,
    setOrder: FrameSetOrder = .sizePositionSize,
) throws -> Bool {
    // A window keeps its size when it's moved to another workspace, and some apps take a while to set a size even if it
    // doesn't change (e.g. Teams takes 10 ms). Asking for the size is quick, and not asking is quicker
    let sizeAlreadyMatches: Bool = if let size {
        switch sizeMatch {
            case .matches: true
            case .differs: false
            case .unknown: window.getIndividual(Ax.sizeAttr)?.isNear(size) == true
        }
    } else {
        false
    }
    if let size, sizeAlreadyMatches {
        guard let topLeft else { return true }
        try job.checkCancellation()
        var isSuccess = window.set(Ax.topLeftCornerAttr, topLeft)
        guard verifySizeAfterMove else { return isSuccess }
        try job.checkCancellation()
        // The move can change the size, e.g. on a monitor where the window doesn't fit
        if window.getIndividual(Ax.sizeAttr)?.isNear(size) != true { isSuccess = window.set(Ax.sizeAttr, size) && isSuccess }
        return isSuccess
    }
    guard let topLeft, let size else {
        if let size { return window.set(Ax.sizeAttr, size) }
        try job.checkCancellation()
        return topLeft.map { window.set(Ax.topLeftCornerAttr, $0) } ?? true
    }
    func setSize() -> Bool { window.set(Ax.sizeAttr, size) }
    func setPosition() -> Bool { window.set(Ax.topLeftCornerAttr, topLeft) }
    var isSuccess: Bool
    switch setOrder {
        case .sizeThenPosition:
            isSuccess = setSize()
            try job.checkCancellation()
            isSuccess = setPosition() && isSuccess
        case .positionThenSize:
            isSuccess = setPosition()
            try job.checkCancellation()
            isSuccess = setSize() && isSuccess
        case .sizePositionSize:
            // Set size and then the position. The order is important https://github.com/nikitabobko/AeroSpace/issues/143
            //                                                        https://github.com/nikitabobko/AeroSpace/issues/335
            isSuccess = setSize()
            try job.checkCancellation()
            isSuccess = setPosition() && isSuccess
            try job.checkCancellation()
            isSuccess = setSize() && isSuccess
    }
    return isSuccess
}

/// Conservative O(1) bounds of where a window can currently be: its last WindowServer-confirmed settled frame, widened
/// by any unconfirmed frame requests since. Never drops confirmed bounds before WindowServer confirms a new settled
/// frame, so apps that clamp their size (minimum size or character-cell grid snap) can't fool 2-set ordering or skip a
/// needed resize.
struct FrameEnvelope: Equatable {
    let minWidth: CGFloat
    let maxWidth: CGFloat
    let minHeight: CGFloat
    let maxHeight: CGFloat
    /// Non-nil only when WindowServer confirmed this exact current size (no unconfirmed requests since)
    let settledSize: CGSize?
    /// Non-nil only when every frame in this envelope lies on the same monitor (its center's monitor visibleRect)
    let monitorVisibleRect: Rect?

    init(settled rect: Rect, monitorVisibleRect: Rect) {
        self.minWidth = rect.width
        self.maxWidth = rect.width
        self.minHeight = rect.height
        self.maxHeight = rect.height
        self.settledSize = rect.size
        self.monitorVisibleRect = monitorVisibleRect
    }

    private init(
        minWidth: CGFloat,
        maxWidth: CGFloat,
        minHeight: CGFloat,
        maxHeight: CGFloat,
        settledSize: CGSize?,
        monitorVisibleRect: Rect?,
    ) {
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        self.settledSize = settledSize
        self.monitorVisibleRect = monitorVisibleRect
    }

    func widened(by rect: Rect, monitorVisibleRect: Rect) -> FrameEnvelope {
        let sameMonitor: Rect? = if let existing = self.monitorVisibleRect,
                                    existing.topLeftCorner == monitorVisibleRect.topLeftCorner,
                                    existing.size == monitorVisibleRect.size
        {
            existing
        } else {
            nil
        }
        return FrameEnvelope(
            minWidth: min(minWidth, rect.width),
            maxWidth: max(maxWidth, rect.width),
            minHeight: min(minHeight, rect.height),
            maxHeight: max(maxHeight, rect.height),
            settledSize: nil,
            monitorVisibleRect: sameMonitor,
        )
    }

    static func == (lhs: FrameEnvelope, rhs: FrameEnvelope) -> Bool {
        lhs.minWidth == rhs.minWidth &&
            lhs.maxWidth == rhs.maxWidth &&
            lhs.minHeight == rhs.minHeight &&
            lhs.maxHeight == rhs.maxHeight &&
            lhs.settledSize == rhs.settledSize &&
            lhs.monitorVisibleRect?.topLeftCorner == rhs.monitorVisibleRect?.topLeftCorner &&
            lhs.monitorVisibleRect?.size == rhs.monitorVisibleRect?.size
    }
}

enum ResizeFrameSource { case accessibility, windowServer }

/// Only seed a missing frame history. A deferred or partly applied job still needs its conservative bounds.
func frameEnvelopeForResize(previous: FrameState?, verified: Rect?, monitorVisibleRectForPoint: (Point) -> Rect) -> FrameEnvelope? {
    if let previous { return previous.currentEnvelope(monitorVisibleRectForPoint: monitorVisibleRectForPoint) }
    return verified.map { FrameEnvelope(settled: $0, monitorVisibleRect: monitorVisibleRectForPoint($0.center)) }
}

/// Whether a window has the size, if it's known without asking the app. See: FrameState.currentEnvelope
enum SizeMatchStatus: Equatable {
    case matches
    case differs
    /// The app is asked
    case unknown
}

/// `envelope`: conservative bounds of the window's current frame. Nil if unknown.
/// Returns `.matches` only from a WindowServer-confirmed settled size (never skips `set(AXSize)` on an unconfirmed
/// frame), and `.differs` whenever `target` is outside the envelope (skipping redundant `get(AXSize)` reads during
/// continuous drags and resizes).
func sizeMatchStatus(envelope: FrameEnvelope?, target: CGSize) -> SizeMatchStatus {
    guard let envelope else { return .unknown }
    if let settledSize = envelope.settledSize {
        return settledSize.isNear(target) ? .matches : .differs
    }
    let widthOutside = target.width <= envelope.minWidth - 1 || target.width >= envelope.maxWidth + 1
    let heightOutside = target.height <= envelope.minHeight - 1 || target.height >= envelope.maxHeight + 1
    return (widthOutside || heightOutside) ? .differs : .unknown
}

/// The order in which setFrame sets the size and the position of a window, when it sets both. macOS keeps a window from
/// going past the edge of the screen: a window that is too big to be moved, or resized where it is, ends up with another
/// frame. Size, position and size again is right wherever the window is, at the cost of a resize more, which takes a while
/// for some apps. See: https://github.com/nikitabobko/AeroSpace/issues/143, https://github.com/nikitabobko/AeroSpace/issues/335
enum FrameSetOrder: Equatable {
    case sizePositionSize
    /// The window gets smaller where it is first, so nothing sticks out
    case sizeThenPosition
    /// The window fits where it goes, at the largest size it could currently have
    case positionThenSize
}

/// `envelope`: conservative bounds of where the window can be now. Nil if unknown. `monitorVisibleRectForPoint`: the
/// visible rect of the monitor that a point is on. Only for a window that stays on its monitor: the size that a move to
/// another monitor ends up with is up to macOS
func frameSetOrder(
    envelope: FrameEnvelope?,
    targetTopLeft: Point,
    targetSize: CGSize,
    monitorVisibleRectForPoint: (Point) -> Rect,
) -> FrameSetOrder {
    guard let envelope, let currentMonitorRect = envelope.monitorVisibleRect else { return .sizePositionSize }
    let targetMonitorRect = monitorVisibleRectForPoint(targetTopLeft)
    guard currentMonitorRect.topLeftCorner == targetMonitorRect.topLeftCorner,
          currentMonitorRect.size == targetMonitorRect.size
    else { return .sizePositionSize }
    if targetSize.width <= envelope.minWidth + 0.5 && targetSize.height <= envelope.minHeight + 0.5 {
        return .sizeThenPosition
    }
    let fitsAtTarget = targetTopLeft.x >= targetMonitorRect.minX - 1 && targetTopLeft.x + envelope.maxWidth <= targetMonitorRect.maxX + 1 &&
        targetTopLeft.y >= targetMonitorRect.minY - 1 && targetTopLeft.y + envelope.maxHeight <= targetMonitorRect.maxY + 1
    return fitsAtTarget ? .positionThenSize : .sizePositionSize
}

/// A move doesn't change the size of a window, unless it ends up on another monitor, where it might not fit. Asking the
/// app for the size after the move takes a while for some apps. `monitorRectForPoint`: the monitor that a point is on
func shouldVerifySizeAfterMove(
    monitorsCount: Int,
    previousRect: Rect?,
    targetTopLeft: Point?,
    monitorRectForPoint: (Point) -> Rect,
) -> Bool {
    if monitorsCount <= 1 { return false }
    if let previousRect, let targetTopLeft {
        let from = monitorRectForPoint(previousRect.center)
        let to = monitorRectForPoint(targetTopLeft)
        if from.topLeftCorner == to.topLeftCorner && from.size == to.size { return false }
    }
    return true
}

/// The frame that AeroSpace asked a window to have, and what came of it. See: MacApp.windowFrameChanged
struct FrameState {
    let requested: RequestedFrame
    /// The window is hidden in the corner. See: MacWindow.hideInCorner
    let isCornerHide: Bool
    let isFloatingResize: Bool
    private let followsUnsettledResize: Bool
    let job: RunLoopJob
    /// Marked by the app's thread, right once the job set the frame. Shared by the copies of the state
    let completion: FrameCompletion
    /// Where the window was before the job, if it's known. Nil once the window settled
    var previousRect: Rect?
    /// The frames that the jobs right before asked for, as long as the window server is yet to confirm where the window
    /// is: right after the app set the frame, it can still have the window at one of them. The latest first, two at most.
    /// See: unconfirmedRequestedRects
    let earlierRequestedRects: [Rect]
    /// Conservative bounds of where the window could be before the job. See: currentEnvelope
    let envelopeBefore: FrameEnvelope?
    /// Where the window server had the window once it got where it was asked to be. Nil until then
    var settled: Rect? = nil
    /// A move or resize of the window was reported, and the window server is yet to be asked about it. See:
    /// WindowFrameChangeChecks
    var isCheckDeferred = false
    /// Counts the reported moves and resizes, so that the answer of the window server about an earlier one doesn't count
    /// for a later one. See: MacApp.deferFrameCheck
    var checkGeneration: UInt64 = 0

    init(
        requested: RequestedFrame,
        isCornerHide: Bool = false,
        isFloatingResize: Bool = false,
        followsUnsettledResize: Bool = false,
        job: RunLoopJob,
        previousRect: Rect? = nil,
        earlierRequestedRects: [Rect] = [],
        envelopeBefore: FrameEnvelope? = nil,
        completion: FrameCompletion = FrameCompletion(),
    ) {
        self.requested = requested
        self.isCornerHide = isCornerHide
        self.isFloatingResize = isFloatingResize
        self.followsUnsettledResize = followsUnsettledResize
        self.job = job
        self.previousRect = previousRect
        self.earlierRequestedRects = earlierRequestedRects
        self.envelopeBefore = envelopeBefore
        self.completion = completion
    }

    /// The frame asked for, if both the position and the size are
    var requestedRect: Rect? {
        guard let topLeft = requested.topLeft, let size = requested.size else { return nil }
        return Rect(topLeftX: topLeft.x, topLeftY: topLeft.y, width: size.width, height: size.height)
    }

    /// The frames that the window server can still have the window at, for the job that replaces this one. None once
    /// the window settled. See: earlierRequestedRects
    var unconfirmedRequestedRects: [Rect] {
        if settled != nil { return [] }
        return Array(([requestedRect].compactMap { $0 } + earlierRequestedRects).prefix(2))
    }

    /// Conservative bounds of where the window can be now, as long as nothing else moved or resized it. Nil if unknown.
    /// Once WindowServer confirms `settled`, narrows back to that exact frame. Until then, keeps `envelopeBefore`
    /// widened by `requested` — even after `isApplied` — because apps can clamp size (minimum size or cell grid) before
    /// WindowServer confirms where they actually landed.
    func currentEnvelope(monitorVisibleRectForPoint: (Point) -> Rect) -> FrameEnvelope? {
        if isCheckDeferred || job.isCancelled { return nil }
        if let settled {
            return FrameEnvelope(settled: settled, monitorVisibleRect: monitorVisibleRectForPoint(settled.center))
        }
        guard let envelopeBefore, let requestedRect else { return nil }
        return envelopeBefore.widened(by: requestedRect, monitorVisibleRect: monitorVisibleRectForPoint(requestedRect.center))
    }

    /// The app set the frame. The window server has the window there a moment later
    var isApplied: Bool {
        get { completion.isApplied }
        set {
            if newValue {
                completion.markApplied(at: .now)
            } else {
                completion.appliedAt = nil
            }
        }
    }

    var appliedAt: ContinuousClock.Instant? {
        get { completion.appliedAt }
        set { completion.appliedAt = newValue }
    }

    func canRetryRestore(_ frame: RequestedFrame, sampledAt: ContinuousClock.Instant) -> Bool {
        guard !isCornerHide, requested == frame else { return false }
        guard let appliedAt else { return job.isCancelled }
        return sampledAt - appliedAt >= .milliseconds(100)
    }

    /// A minimum size or cell grid can leave a tile at a different size from its slot. Only use
    /// the result of this layout, and only as a hint for the next live WindowServer query.
    func settledTileRect(for layout: Rect) -> Rect? {
        guard !isCornerHide, !isCheckDeferred, requestedRect == layout else { return nil }
        return settled
    }

    /// An old or partially applied frame must not become the confirmation for a newer layout. Use the
    /// start of the read, not the time its reply arrived. After the commit grace period a clamp is real.
    func canConfirmBorder(rect: Rect, sampledAt: ContinuousClock.Instant) -> Bool {
        if requested.matches(rect) || settled == rect { return true }
        guard let appliedAt else { return false }
        return sampledAt - appliedAt >= .milliseconds(100)
    }

    /// The state after the window server told that the window is at `rect` (nil if it doesn't know the window). Nil if
    /// something other than the frame job moved or resized the window
    func checked(windowServerRect rect: Rect?, now: ContinuousClock.Instant = .now) -> FrameState? {
        // The job is yet to set the frame: it sets it anyway. Read once: the app's thread can report it any moment
        guard let appliedAt else { return self }
        guard let rect else { return nil }
        // Anything that moves or resizes the window once it settled is something else
        if let settled { return RequestedFrame(topLeft: settled.topLeftCorner, size: settled.size).matches(rect) ? self : nil }
        if matchesRequested(rect) {
            return settledAt(rect)
        }
        // Right after the app set the frame, the window server can still have the window where it was, or partly moved.
        // Checked before clamped outcomes so a shrink doesn't settle at the pre-shrink size before the window server updates
        let stayedPut = previousRect.map { RequestedFrame(topLeft: $0.topLeftCorner, size: $0.size).matches(rect) } ?? false
        if now - appliedAt < .milliseconds(100), stayedPut || (!isCornerHide && isOnTheWay(rect)) {
            return self
        }
        if matchesClampedOutcome(rect, stayedPut: stayedPut) {
            return settledAt(rect)
        }
        return nil
    }

    /// The window server is yet to commit all of the frame: it still has the window where an earlier job put it, or
    /// with only the size or only the position that this job set. setFrame sets them one after another
    private func isOnTheWay(_ rect: Rect) -> Bool {
        // A placement can overtake the size reply of a clamped resize. Until the new frame commits,
        // either position may have that as-yet-unknown size. Don't drop the new job on that sample.
        if followsUnsettledResize, let resize = earlierRequestedRects.first, let requestedRect,
           rect.topLeftCorner == resize.topLeftCorner || rect.topLeftCorner == requestedRect.topLeftCorner { return true }
        let origins = [previousRect].compactMap { $0 } + earlierRequestedRects
        return origins.contains { origin in
            if RequestedFrame(topLeft: origin.topLeftCorner, size: origin.size).matches(rect) { return true }
            guard let topLeft = requested.topLeft, let size = requested.size else { return false }
            return RequestedFrame(topLeft: origin.topLeftCorner, size: size).matches(rect) ||
                RequestedFrame(topLeft: topLeft, size: origin.size).matches(rect)
        }
    }

    private func settledAt(_ rect: Rect) -> FrameState {
        var result = self
        result.settled = rect
        result.previousRect = nil
        return result
    }

    private func matchesRequested(_ rect: Rect) -> Bool {
        if isCornerHide {
            // macOS doesn't let the title bar go below the screen: it moves the window up
            guard let topLeft = requested.topLeft else { return false }
            return areNear(rect.topLeftX, topLeft.x) && rect.topLeftY <= topLeft.y + 1 && rect.topLeftY >= topLeft.y - 150 &&
                previousRect.map { $0.size.isNear(rect.size) } ?? true
        }
        // What isn't asked for is as it was: a move, e.g. from the corner, keeps the size
        let expected = RequestedFrame(topLeft: requested.topLeft ?? previousRect?.topLeftCorner, size: requested.size ?? previousRect?.size)
        return expected.matches(rect)
    }

    /// Where the job put the window after the app clamped its size (e.g. minimum size, or character-cell grid snap)
    private func matchesClampedOutcome(_ rect: Rect, stayedPut: Bool) -> Bool {
        guard !isCornerHide, let size = requested.size else { return false }
        let expectedTopLeft = requested.topLeft ?? previousRect?.topLeftCorner
        let isInPlace = expectedTopLeft.map { areNear($0.x, rect.topLeftX) && areNear($0.y, rect.topLeftY) } ?? true
        guard isInPlace else { return false }
        // A floating window can have a maximum size too. Keep the job while the command measures
        // that size for recentering. A move away from the requested position still supersedes it.
        if isFloatingResize, !stayedPut { return true }
        // The app doesn't let the window be that small
        if rect.width >= size.width - 1 && rect.height >= size.height - 1 { return true }
        // E.g. terminals snapping down to a whole character cell after moving/resizing
        return !stayedPut && rect.width >= size.width - 40 && rect.height >= size.height - 40
    }
}

/// When a frame job set the frame. Marked on the app's thread and read on the main thread, so that waitForFrames learns
/// it right away, rather than once the main thread gets to it
final class FrameCompletion: Sendable {
    private let state = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)

    var appliedAt: ContinuousClock.Instant? {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }

    var isApplied: Bool { appliedAt != nil }

    /// The first time counts
    func markApplied(at instant: ContinuousClock.Instant) {
        state.withLock { if $0 == nil { $0 = instant } }
    }
}

/// The running apps that aren't regular ones, e.g. background helpers, and AeroSpace doesn't look at their windows. Asking
/// an app for its activation policy is a call to another process, and ~100 of them run. So they're asked once, rather
/// than again whenever any app launches or quits. A full rescan asks them all again: an app can become a regular one
struct NonRegularPids {
    private var pids: Set<pid_t> = []

    /// The running apps to ask for their activation policy. `registered`: the apps that are known already
    mutating func pidsToCheck(running: [pid_t], registered: Set<pid_t>, isFullRescan: Bool) -> Set<pid_t> {
        if isFullRescan {
            pids = []
        } else {
            // The pid of an app that quit can be given to another one
            pids.formIntersection(running)
        }
        return Set(running).subtracting(registered).subtracting(pids)
    }

    mutating func insert(_ pid: pid_t) {
        pids.insert(pid)
    }

    /// The apps quit. Their pids can be given to other apps
    mutating func remove(_ quit: [pid_t]) {
        pids.subtract(quit)
    }
}

/// A change of the running apps, as macOS tells. See: RunningAppsChangeLog
enum RunningAppsChange<App> {
    case launched([App])
    case quit([pid_t])
    /// E.g. the whole list was replaced. The apps are listed again
    case unknown
}

extension RunningAppsChange: Sendable where App: Sendable {}

/// What a refresh has to do to register the apps that launched since the last time
enum RunningAppsWork<App> {
    case upToDate
    /// Every running app is listed, e.g. the first time, or for the full rescan
    case listAll
    /// Only the apps that launched or quit
    case apply(launched: [App], quit: [pid_t])
}

/// The changes of the running apps since they were registered last. Listing all of them, ~100, for any background helper
/// that launches or quits takes a while. See: MacApp.refreshAllAndGetAliveWindowIds
struct RunningAppsChangeLog<App> {
    /// Too many changes before a refresh: all the apps are listed instead
    static var maxChanges: Int { 64 }

    private(set) var generation = 0
    private var changes: [(generation: Int, change: RunningAppsChange<App>)] = []
    /// Nil until the apps are listed
    private var doneGeneration: Int? = nil

    mutating func record(_ change: RunningAppsChange<App>) {
        generation += 1
        changes.append((generation, change))
        if changes.count > Self.maxChanges { changes = [(generation, .unknown)] }
    }

    /// `isFullRescan`: every app is listed anyway
    func pendingWork(isFullRescan: Bool) -> RunningAppsWork<App> {
        guard let doneGeneration, !isFullRescan else { return .listAll }
        var launched: [App] = []
        var quit: [pid_t] = []
        for (generation, change) in changes where generation > doneGeneration {
            switch change {
                case .launched(let apps): launched += apps
                case .quit(let pids): quit += pids
                case .unknown: return .listAll
            }
        }
        return launched.isEmpty && quit.isEmpty ? .upToDate : .apply(launched: launched, quit: quit)
    }

    /// The work for the changes up to `generation` is done. A refresh that was cancelled midway doesn't call it, and the
    /// next one does the work again
    mutating func markDone(upTo generation: Int) {
        doneGeneration = max(doneGeneration ?? generation, generation)
        changes.removeAll { $0.generation <= generation }
    }
}

/// What a move or resize of a window that was reported is. See: MacApp.windowFrameChanged
enum FrameChangeOutcome {
    /// The window is where AeroSpace put it, or is about to be put by a job that is yet to report
    case matchesOwnFrame
    case changed
}

/// A job that changes the window's frame is yet to run. `job`: the last frame or native state job for the window, if any.
/// `frame`: the frame that a frame job asked for, if any. See: MacApp.hasPendingFrameChange
func isFrameChangePending(job: RunLoopJob?, frame: FrameState?) -> Bool {
    guard let job, !job.isCancelled else { return false }
    guard let frame, frame.job === job else { return true } // E.g. native fullscreen
    return !frame.isApplied
}

/// Something other than the frame job moved or resized the window, e.g. the user drags its edge. The job is done with
/// the window by then: kept, it would count as a pending change, and every tick of the drag would ask the app where the
/// window is. A job of another kind, e.g. for native fullscreen, stays. See: isFrameChangePending
func dropFrameChangedBySomethingElse(
    _ windowId: OpaqueWindowId,
    frames: inout [OpaqueWindowId: FrameState],
    jobs: inout [OpaqueWindowId: RunLoopJob],
) {
    guard let frame = frames.removeValue(forKey: windowId) else { return }
    if jobs[windowId] === frame.job { jobs.removeValue(forKey: windowId) }
}

/// A window to ask the window server about, as its frame was when it was asked. See: MacApp.windowFrameChanged
private struct FrameCheck {
    let job: RunLoopJob
    let checkGeneration: UInt64
    let nativeWindowId: UInt32?
}

struct RequestedFrame: Equatable {
    let topLeft: Point?
    let size: CGSize?

    /// The window has this frame, give or take a point
    func matches(_ rect: Rect) -> Bool {
        if let topLeft, !areNear(topLeft.x, rect.topLeftX) || !areNear(topLeft.y, rect.topLeftY) { return false }
        if let size, !size.isNear(rect.size) { return false }
        return true
    }
}

private func areNear(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 1 }

extension CGSize {
    /// Give or take a point. Apps round sizes differently
    fileprivate func isNear(_ other: CGSize) -> Bool {
        areNear(width, other.width) && areNear(height, other.height)
    }
}

private enum RefreshProbeResult: Sendable {
    case completed([UInt32: WindowLifeStatus], [UInt32: AxNativeTabGroupFingerprint])
    case timedOut(remainingWindowIds: [UInt32])
}

private enum AxRefreshProbeOutcome {
    case succeeded
    case timedOut
    case cancelled
}

/// Exponential backoff and in-flight tracking for an app whose AX refresh timed out (`kAXErrorCannotComplete`), so one
/// stalled background app doesn't stall every subsequent refresh session or pile up duplicate probes on its AX thread
struct AxRefreshBackoff: Equatable, Sendable {
    static let initialDelay: Duration = .seconds(2)
    static let maxDelay: Duration = .seconds(10)

    private(set) var consecutiveTimeouts: Int = 0
    private(set) var backoffUntil: ContinuousClock.Instant? = nil
    private(set) var isProbeInFlight: Bool = false

    func shouldSkipBackgroundProbe(now: ContinuousClock.Instant) -> Bool {
        if isProbeInFlight { return true }
        if let backoffUntil, now < backoffUntil { return true }
        return false
    }

    mutating func beginProbe() {
        isProbeInFlight = true
    }

    mutating func endProbeSucceeded() {
        isProbeInFlight = false
        consecutiveTimeouts = 0
        backoffUntil = nil
    }

    mutating func endProbeTimedOut(now: ContinuousClock.Instant) {
        isProbeInFlight = false
        consecutiveTimeouts += 1
        let shift = min(consecutiveTimeouts - 1, 3)
        let delay = min(Self.initialDelay * (1 << shift), Self.maxDelay)
        backoffUntil = now + delay
    }

    mutating func endProbeCancelled() {
        isProbeInFlight = false
    }

    /// Clears the timeout cooldown (e.g. when the user activates/unhides the app or it emits a live AX notification)
    mutating func resetBackoff() {
        consecutiveTimeouts = 0
        backoffUntil = nil
    }
}

enum WindowlessAppReopenTarget: Equatable {
    case openBundle(URL)
    case activate
}

/// Decides how to bring a running app with no managed windows to the front so it opens a window:
/// prefer `NSWorkspace.openApplication` on its bundle (which sends `kAEReopenApplication` like clicking the Dock icon),
/// falling back to its bundle ID if the original path moved, then plain activation if no bundle URL can be resolved,
/// and skipping terminated apps so `--no-launch` callers never relaunch an app that just quit
func resolveWindowlessAppReopenTarget(
    isTerminated: Bool,
    bundleURL: URL?,
    bundleIdentifier: String?,
    fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
    urlForBundleId: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
) -> WindowlessAppReopenTarget? {
    guard !isTerminated else { return nil }
    if let bundleURL, fileExists(bundleURL) {
        return .openBundle(bundleURL)
    }
    if let url = bundleIdentifier.flatMap(urlForBundleId) {
        return .openBundle(url)
    }
    return .activate
}
