import AppKit
import Common
import OrderedCollections

/// Every window that AeroSpace moves tells about it, and asking the window server whether it's where AeroSpace put it
/// takes a while. A light session would wait for it on its way to the focus otherwise, e.g. for every window that it shows
/// or hides. So the windows that aren't dragged are asked about later, all in one request, on a later turn of the main
/// actor: once the session focused the window and finished, or once they are reported. The main actor doesn't wait for
/// the answer. See: MacApp.windowFrameChanged
@MainActor
enum WindowFrameChangeChecks {
    private static var queue = DeferredFrameChecks<OpaqueWindowId, PendingFrameCheck>()
    /// One flush at a time. It takes the windows that are reported meanwhile too
    private static var isFlushing = false

    static func enqueue(_ window: MacWindow, notif: String) {
        window.macApp.deferFrameCheck(window.windowId)
        queue.enqueue(window.windowId, PendingFrameCheck(window: window, notif: notif))
        scheduleFlushIfNeeded()
    }

    /// The windows are asked about once `body` ends, after the work that the session does on the same turn of the main
    /// actor
    static func held<T>(_ body: @MainActor () async throws -> T) async throws -> T {
        queue.hold()
        defer {
            queue.release()
            scheduleFlushIfNeeded()
        }
        return try await body()
    }

    private static func scheduleFlushIfNeeded() {
        if queue.isHeld || !queue.hasPending || isFlushing { return }
        isFlushing = true
        Task.startUnstructured { @MainActor in
            defer { isFlushing = false }
            while true {
                let pending = queue.takeForFlush()
                if pending.isEmpty { break }
                await check(pending)
            }
        }
    }

    private static func check(_ pending: [PendingFrameCheck]) async {
        let state = signposter.beginInterval("windowFrameChangedBatch", "windows: \(pending.count)")
        let outcomes = await MacApp.windowFramesChangedAsync(pending.map { ($0.window.macApp, $0.window.windowId) })
        signposter.endInterval("windowFrameChangedBatch", state)
        for (check, outcome) in zip(pending, outcomes) where outcome == .changed { forgetFloatingFillChangedElsewhere(check.window) }
        if let notif = refreshNotif(notifs: pending.map(\.notif), outcomes: outcomes) {
            scheduleCancellableCompleteRefreshSession(.ax(notif))
        }
    }
}

private struct PendingFrameCheck {
    let window: MacWindow
    let notif: String
}

/// The notification to refresh for: the last one of the windows that something other than AeroSpace moved or resized.
/// Nil if there's none of them
func refreshNotif(notifs: [String], outcomes: [FrameChangeOutcome]) -> String? {
    zip(notifs, outcomes).reversed().first(where: { $0.1 == .changed })?.0
}

/// The windows to ask the window server about, once per window. The last notification counts. See: WindowFrameChangeChecks
struct DeferredFrameChecks<Key: Hashable, Value> {
    private var pending: OrderedDictionary<Key, Value> = [:]
    private var holdCount = 0

    /// A session is on its way to the focus. The windows are asked about once it gets there
    var isHeld: Bool { holdCount > 0 }

    var hasPending: Bool { !pending.isEmpty }

    mutating func enqueue(_ key: Key, _ value: Value) {
        pending[key] = value
    }

    mutating func hold() {
        holdCount += 1
    }

    /// The windows are taken by the next flush, unless another session still holds them
    mutating func release() {
        holdCount -= 1
    }

    /// Returns the windows to ask about now: none while they are held
    mutating func takeForFlush() -> [Value] {
        if isHeld { return [] }
        defer { pending = [:] }
        return Array(pending.values)
    }
}

/// When a moved or resized window is asked about. See: WindowFrameChangeChecks
enum FrameCheckTiming: Equatable {
    case now
    case later
}

/// `needsWindowServerRectCheck`: see MacApp.needsWindowServerRectCheck. `mayBeDraggedWithMouse`: see
/// mayBeManipulatedWithMouse. A drag doesn't wait
func frameCheckTiming(needsWindowServerRectCheck: Bool, mayBeDraggedWithMouse: Bool) -> FrameCheckTiming {
    needsWindowServerRectCheck && !mayBeDraggedWithMouse ? .later : .now
}

/// isManipulatedWithMouse can only be true for such a window. It's false for the other windows while one is dragged
@MainActor
func mayBeManipulatedWithMouse(_ window: Window) -> Bool {
    if window.isHiddenInCorner || !isLeftMouseButtonDown { return false }
    return currentlyManipulatedWithMouseWindowId == nil || currentlyManipulatedWithMouseWindowId == window.windowId
}

/// `window` was moved or resized. Returns it if it's dragged with the mouse. A refresh is scheduled otherwise, unless it's
/// where AeroSpace put it. See: movedObs, resizedObs
@MainActor
func onWindowFrameChanged(_ window: Window?, notif: String) async throws -> Window? {
    guard let window else {
        scheduleCancellableCompleteRefreshSession(.ax(notif))
        return nil
    }
    let mayBeDragged = mayBeManipulatedWithMouse(window)
    // The first drag notification can wait on the app for its focused window. Hide before that wait.
    if mayBeDragged { FocusedWindowBorder.shared.hide(ifTarget: window) }
    let frameOutcome: FrameChangeOutcome
    if let window = window as? MacWindow {
        if window.borderVisibility == .unverified { FocusedWindowBorder.shared.movedWhileWaiting(window) }
        let needsCheck = window.macApp.needsWindowServerRectCheck(window.windowId)
        switch frameCheckTiming(needsWindowServerRectCheck: needsCheck, mayBeDraggedWithMouse: mayBeDragged) {
            case .later:
                WindowFrameChangeChecks.enqueue(window, notif: notif)
                return nil
            case .now:
                frameOutcome = window.macApp.windowFrameChanged(window.windowId)
        }
    } else {
        frameOutcome = .changed
    }
    // Something else than AeroSpace moved or resized it, e.g. the user with the mouse or a keyboard shortcut
    if frameOutcome == .changed { forgetFloatingFillChangedElsewhere(window) }
    guard mayBeDragged, try await isManipulatedWithMouse(window) else {
        // Every window that AeroSpace moves tells about it. A refresh for that would only cancel the one that is
        // running, e.g. halfway through a workspace switch
        if frameOutcome == .changed { scheduleCancellableCompleteRefreshSession(.ax(notif)) }
        return nil
    }
    return window
}
