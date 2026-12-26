import AppKit
import Common

/// Hiding the active app asks macOS to choose a successor. That choice can arrive *after* our activation,
/// dismissing the newly summoned pop-up. Keep the old app visible until macOS confirms the new one is in front.
@MainActor
final class PopupHandoff {
    private enum Phase {
        case activating
        case hiding(ContinuousClock.Instant)
        case recovering(pid_t)
        case recovered
    }

    private static var current: PopupHandoff?
    private static let lifetime: Duration = .milliseconds(300)
    private(set) static var latestRequest: UInt64 = 0

    private let outgoing: pid_t
    private let target: Window
    private let started: ContinuousClock.Instant
    private var phase = Phase.activating
    private var timeout: Task<Void, Never>?

    private init(from: Window, to: Window, now: ContinuousClock.Instant) {
        outgoing = from.app.pid
        target = to
        started = now
    }

    /// Registration and waiting for frames can suspend one shortcut while another one finishes.
    @discardableResult static func newRequest() -> UInt64 {
        latestRequest &+= 1
        cancel()
        return latestRequest
    }

    /// The command returns success when another request took over, so its exit code alone can't
    /// distinguish a completed switch from a superseded one.
    static func isCurrent(_ request: UInt64, shortcut: AppSwitchShortcut?, at stage: AppSwitchShortcut.Stage) -> Bool {
        guard request == latestRequest else {
            shortcut?.finish(.superseded, at: stage)
            return false
        }
        return true
    }

    static func isTarget(_ window: Window) -> Bool { current?.target === window }

    static func cancelIfTarget(_ window: Window) {
        if isTarget(window) { cancel() }
    }

    private static func cancel() {
        guard let handoff = current else { return }
        current = nil
        handoff.timeout?.cancel()
        if case .activating = handoff.phase { MacApp.cancelNativeFocus(of: handoff.target.windowId) }
    }

    static func begin(from previous: Window?, to target: Window, now: ContinuousClock.Instant = .now) {
        guard let previous, previous.app.pid != target.app.pid, previous.scratchpad != nil, target.scratchpad != nil,
              !previous.app.isAppHidden, !previous.app.isPopupKeptOpen,
              previous.nodeWorkspace === target.nodeWorkspace else { return }
        let handoff = PopupHandoff(from: previous, to: target, now: now)
        current = handoff
        clearCachedNativeFocus(forPid: target.app.pid)
        target.nativeFocus()
        // One deadline, no polling. A missed notification or a failed activation must not leave two pop-ups up.
        handoff.timeout = Task.startUnstructured { @MainActor [weak handoff] in
            try? await Task.sleep(until: now + lifetime, clock: .continuous)
            guard !Task.isCancelled, let handoff, current === handoff else { return }
            cancel()
            switch handoff.phase {
                case .hiding, .recovered: return
                case .activating, .recovering: break
            }
            guard handoff.isValid else { return }
            guard let front = NSWorkspace.shared.frontmostApplication, front.activationPolicy == .regular else { return }
            clearCachedNativeFocus(forPid: front.processIdentifier)
            _ = hidePopups(otherThanPid: front.processIdentifier, reason: "pop-up activation timeout")
            scheduleCancellableCompleteRefreshSession(.globalObserver("pop-up activation timeout"))
        }
    }

    private var isValid: Bool {
        TrayMenuModel.shared.isEnabled && target.lifeStatus == .alive && target.scratchpad != nil && target.isFloating &&
            Window.get(byId: target.windowId) === target && globalFocus.windowOrNil === target && !target.isHiddenPopup
    }

    /// Only queried on a conflicting activation, never on the shortcut path. A click (including the desktop),
    /// Cmd-Tab, or another shortcut always takes precedence over recovering a system-selected fallback.
    private var receivedInput: Bool {
        let elapsed = started.duration(to: .now)
        return [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown].contains {
            let seconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0)
            return seconds < 1 && Duration.seconds(seconds) < elapsed
        }
    }

    /// A previous hide can complete after the next unhide, or vice versa. Only override a notification
    /// contradicting an outstanding request, never a new user action such as Cmd-H or a Dock click.
    static func supersedesVisibilityChange(of pid: pid_t, hidden: Bool, hadInput: Bool? = nil) -> Bool {
        guard let current, pid == (hidden ? current.target.app.pid : current.outgoing), current.isValid else { return false }
        return !(hadInput ?? current.receivedInput)
    }

    /// An AX reply can belong to the app that was frontmost *before* the shortcut, or before a retry.
    static func ignoresFocusSample(_ window: Window, now: ContinuousClock.Instant) -> Bool {
        guard let current else { return false }
        let pid = window.app.pid
        if pid == current.target.app.pid, case .hiding = current.phase { return false }
        let front = isUnitTest ? appForTests?.pid : NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard front == pid else { return true }
        if pid == current.outgoing, case .activating = current.phase, now < current.started + lifetime { return true }
        return ignoresActivation(pid, isPopup: window.scratchpad != nil, now: now)
    }

    /// Both the activation notification and the focus sample can arrive first. Let the normal click-away path
    /// hide the outgoing app once the destination is confirmed. Don't extend the grace period on duplicate samples.
    static func ignoresActivation(
        _ pid: pid_t,
        isPopup: Bool,
        now: ContinuousClock.Instant = .now,
        hadInput: Bool? = nil,
    ) -> Bool {
        guard let current else { return false }
        guard current.isValid, now < current.started + lifetime else {
            cancel()
            return false
        }
        if pid == current.target.app.pid {
            switch current.phase {
                case .activating: current.phase = .hiding(now)
                case .hiding, .recovered: break
                case .recovering: current.phase = .recovered
            }
            return false
        }
        if (!isPopup || pid == current.outgoing) && !(hadInput ?? current.receivedInput) {
            switch current.phase {
                case .activating where pid == current.outgoing: return true
                case .hiding(let hide) where now < hide + .milliseconds(90):
                    // A hide already in flight can still complete after the switch. Reassert the target once.
                    current.phase = .recovering(pid)
                    if let app = current.target.app as? MacApp {
                        MacApp.activateNow(app.nsApp)
                        eventLog("Pop-up \(current.target.logDescription) reactivated after fallback to pid \(pid)")
                    } else {
                        current.target.nativeFocus()
                    }
                    return true
                case .recovering(let fallback) where pid == fallback: return true
                default: break
            }
        }
        cancel()
        return false
    }
}
