import AppKit
import Common

@MainActor
var appForTests: (any AbstractApp)? = nil

@MainActor
private var focusedApp: (any AbstractApp)? {
    get async throws {
        if isUnitTest {
            return appForTests
        } else {
            check(appForTests == nil)
            return switch NSWorkspace.shared.frontmostApplication {
                case let frontmostApplication?: try await MacApp.getOrRegister(frontmostApplication)
                case nil: nil
            }
        }
    }
}

@MainActor
func getNativeFocusedWindow(_ cm: CancellationMode) async throws -> Window? {
    try await focusedApp?.getFocusedWindow(cm)
}

/// Timeout for asking the frontmost app for its focused window in a light session:
/// - Same app as `globalFocus`: short, so a busy outgoing app doesn't delay hotkeys
/// - Different app from `globalFocus`: macOS already switched frontmost apps, so give slower Catalyst/Electron apps
///   (e.g. Messages taking 60–110 ms) enough room to respond instead of keeping stale focus
func lightSessionFocusQueryTimeout(frontmostPid: pid_t?, currentFocusedPid: pid_t?) -> Duration {
    if let frontmostPid, frontmostPid != currentFocusedPid {
        return .milliseconds(120)
    }
    return .milliseconds(25)
}

/// Runs `fetch` with a `timeout`. Returns `nil` if `fetch` doesn't finish in time; if `fetch` already completed right
/// around the timeout boundary, returns its value instead of discarding it
@MainActor
func awaitWithTimeout<T: Sendable>(
    timeout: Duration,
    fetch: @escaping @Sendable @MainActor () async throws -> T,
) async throws -> T? {
    try await withThrowingTaskGroup(of: T?.self, returning: T?.self) { group in
        group.addTask { @Sendable @MainActor in try await fetch() }
        group.addTask { @Sendable in
            try await Task.sleep(for: timeout)
            return nil
        }
        let first = try await group.next()
        group.cancelAll()
        if let first, let value = first {
            return value
        }
        // `withThrowingTaskGroup` waits for all child tasks to exit before returning anyway; if `fetch` already
        // produced its value before noticing cancellation, keep it instead of dropping it
        while let next = try? await group.next() {
            if let value = next { return value }
        }
        try Task.checkCancellation()
        return nil
    }
}

/// Picks the frontmost conventional managed window for a pid from window-server front-to-back order
@MainActor
func selectTopmostManagedWindow(
    fromOrderedWindowIds windowIds: [CGWindowID],
    windowForId: (CGWindowID) -> Window?,
) -> Window? {
    for nativeWindowId in windowIds {
        guard let window = windowForId(nativeWindowId), !window.isHiddenPopup else { continue }
        switch window.windowParentCases {
            case .tilingContainer, .floatingWindowsContainer, .macosFullscreenWindowsContainer:
                return window
            case .macosMinimizedWindowsContainer, .macosHiddenAppsWindowsContainer, .macosPopupWindowsContainer, nil:
                continue
        }
    }
    return nil
}

@MainActor
func topmostManagedWindowFromWindowServer(forPid pid: pid_t) -> Window? {
    guard !isUnitTest, let app = MacApp.allAppsMap[pid], !app.isAppHidden else { return nil }
    return selectTopmostManagedWindow(
        fromOrderedWindowIds: windowServerOnScreenWindowIdsInFrontToBackOrder(forPid: pid),
        windowForId: { Window.get(byNativeId: $0, pid: pid) },
    )
}

/// Nil if the app doesn't tell within `timeout`, e.g. it's busy. It isn't waited for then. No `timeout`: waits
@MainActor
func getNativeFocusedWindow(timeout: Duration?) async throws -> MainActorRef<Window?>? {
    guard let timeout else { return MainActorRef(try await getNativeFocusedWindow(.cancellable)) }
    if let resolved = try await awaitWithTimeout(timeout: timeout, fetch: { MainActorRef(try await getNativeFocusedWindow(.cancellable)) }) {
        return resolved
    }
    // Timed out: if macOS already switched to a different app whose windows are known, fall back to the window
    // server's Z-order so stale focus on the previous app doesn't linger or hijack the next switch
    if !isUnitTest,
       let frontmostApp = NSWorkspace.shared.frontmostApplication,
       frontmostApp.processIdentifier != globalFocus.windowOrNil?.app.pid,
       let fallbackWindow = topmostManagedWindowFromWindowServer(forPid: frontmostApp.processIdentifier)
    {
        return MainActorRef(fallbackWindow)
    }
    return nil
}
