import AppKit
import Common

/// Which app is in front, and which apps are hidden, as far as the focused window's border is concerned. Asking macOS for
/// them is a call to another process, and the border is updated at the end of every session. So they're tracked from the
/// notifications instead. Only the border uses it: the focus still asks macOS, which knows right away when another app,
/// e.g. a launcher, takes it. See: updateFocusedWindowBorder
struct FocusedBorderAppState {
    /// How long an app that AeroSpace activated counts as the one in front before macOS tells so. The activation might
    /// have failed otherwise
    static let optimisticActivationTtl: Duration = .milliseconds(500)

    private(set) var frontmostPid: pid_t? = nil
    /// The app that AeroSpace activated, until macOS tells which app is in front, or the activation took too long
    private(set) var optimisticFrontmost: (pid: pid_t, expiresAt: ContinuousClock.Instant)? = nil
    private(set) var hiddenPids: Set<pid_t> = []
    private var focusSample: UInt64 = 0
    private var windowlessPid: pid_t?

    mutating func beginFocusSample() -> UInt64 {
        focusSample &+= 1
        return focusSample
    }

    /// Logical focus is retained when the user clicks the desktop. Only a definitive native reply can disqualify
    /// the border; timeouts, unsupported attributes and stale replies must not clear it.
    mutating func recordFocusSample(_ sample: UInt64, pid: pid_t, hasWindow: Bool) {
        guard sample == focusSample, pid == frontmostPid else { return }
        windowlessPid = hasWindow ? nil : pid
    }

    /// What macOS tells when asked. An activation by AeroSpace that is yet to be told about still counts
    mutating func seed(frontmostPid: pid_t?, hiddenPids: Set<pid_t>) {
        focusSample &+= 1
        windowlessPid = nil
        self.frontmostPid = frontmostPid
        self.hiddenPids = hiddenPids
    }

    /// macOS told that the app is in front
    mutating func appActivated(_ pid: pid_t) {
        focusSample &+= 1
        windowlessPid = nil
        frontmostPid = pid
        optimisticFrontmost = nil
        hiddenPids.remove(pid) // An activated app isn't hidden anymore
    }

    mutating func appHidden(_ pid: pid_t) {
        hiddenPids.insert(pid)
    }

    mutating func appUnhidden(_ pid: pid_t) {
        hiddenPids.remove(pid)
    }

    /// macOS activates another app and tells about it
    mutating func appTerminated(_ pid: pid_t) {
        hiddenPids.remove(pid)
        if frontmostPid == pid { frontmostPid = nil }
        if optimisticFrontmost?.pid == pid { optimisticFrontmost = nil }
    }

    /// AeroSpace asked macOS to activate the app. macOS tells once it did, unless the app was in front already
    mutating func activatedByAeroSpace(_ pid: pid_t, now: ContinuousClock.Instant) {
        focusSample &+= 1
        windowlessPid = nil
        optimisticFrontmost = (pid, now + Self.optimisticActivationTtl)
    }

    func frontmostPid(at now: ContinuousClock.Instant) -> pid_t? {
        if let optimisticFrontmost, now < optimisticFrontmost.expiresAt { return optimisticFrontmost.pid }
        return frontmostPid
    }

    /// The app is in front and not hidden
    func isInUse(_ pid: pid_t, at now: ContinuousClock.Instant) -> Bool {
        guard !hiddenPids.contains(pid), frontmostPid(at: now) == pid else { return false }
        return windowlessPid != pid || optimisticFrontmost.map { now < $0.expiresAt } == true
    }
}

@MainActor var focusedBorderAppState = FocusedBorderAppState()

/// Asks macOS, e.g. at startup, or in case a notification was missed. Only the registered apps can have the border, and
/// asking an app whether it's hidden is a call to another process
@MainActor func seedFocusedBorderAppState() {
    focusedBorderAppState.seed(
        frontmostPid: NSWorkspace.shared.frontmostApplication?.processIdentifier,
        hiddenPids: Set(MacApp.allAppsMap.values.filter { $0.nsApp.isHidden }.map(\.pid)),
    )
}

/// AeroSpace asked macOS to activate the app. If macOS doesn't tell in time that it did, e.g. the activation failed, the
/// border is updated again, so that it doesn't stay on a window of an app that isn't in front
@MainActor func recordActivationByAeroSpace(_ pid: pid_t) {
    let now = ContinuousClock.now
    focusedBorderAppState.activatedByAeroSpace(pid, now: now)
    let expiresAt = now + FocusedBorderAppState.optimisticActivationTtl
    Task.startUnstructured { @MainActor in
        try? await Task.sleep(until: expiresAt + .milliseconds(1), clock: .continuous)
        guard focusedBorderAppState.optimisticFrontmost?.expiresAt == expiresAt,
              !focusedBorderAppState.isInUse(pid, at: .now),
              TrayMenuModel.shared.isEnabled
        else { return }
        updateFocusedWindowBorder()
    }
}
