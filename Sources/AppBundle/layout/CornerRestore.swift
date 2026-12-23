import AppKit
import Common

/// Moving a window out of its parking corner is asynchronous. In particular, a timed-out AX request can leave the
/// window parked even after the layout considers its workspace visible. One instance per trip out of the corner:
/// another hide/show, minimization or close makes all outstanding observations of this trip obsolete.
@MainActor
final class CornerRestore {
    private weak var workspace: Workspace?
    private let display: Rect
    private let floatingPosition: Point?
    private(set) var started = false

    init(workspace: Workspace, floatingPosition: Point?) {
        self.workspace = workspace
        display = workspace.workspaceMonitorInfo.visibleRect
        self.floatingPosition = floatingPosition
    }

    private struct Check {
        let window: MacWindow
        let nativeId: CGWindowID
        let restore: CornerRestore
    }

    // The normal case takes one batched query off the session path. The later observations only include windows
    // still missing. Allow a final observation after the last retry, even for a slow AX app.
    private static let checks: [(ms: Int, retry: Bool)] = [
        (0, false), (16, false), (50, false), (150, true), (240, false), (550, false),
        (1200, true), (1400, false), (2400, false), (4400, true), (4700, false), (7000, false),
    ]

    static func verify(_ windows: [MacWindow]) {
        let batch = windows.compactMap { window -> Check? in
            guard let restore = window.cornerRestore, !restore.started,
                  let id = window.macApp.nativeWindowId(of: window.windowId) else { return nil }
            restore.started = true
            return Check(window: window, nativeId: id, restore: restore)
        }
        if batch.isEmpty { return }
        Task.startUnstructured { @MainActor in
            var pending = batch
            let start = ContinuousClock.now
            for (ms, retry) in checks {
                if ms > 0 { try await Task.sleep(until: start + .milliseconds(ms), clock: .continuous) }
                pending.removeAll { $0.window.cornerRestore !== $0.restore }
                if pending.isEmpty { return }
                let sampledAt = ContinuousClock.now
                guard let snapshots = await fetchWindowSnapshots(pending.map(\.nativeId)) else { continue }
                let displays = globalUnsortedMonitorInfos.map(\.visibleRect)
                for check in pending where check.window.cornerRestore === check.restore {
                    check.restore.observe(check, snapshots[check.nativeId], displays, retry: retry, sampledAt: sampledAt)
                }
                if pending.allSatisfy({ $0.window.cornerRestore !== $0.restore }) { return }
            }
            for check in pending where check.window.cornerRestore === check.restore {
                check.window.cornerRestore = nil // A later event can still verify it, but won't start another retry loop
                FocusedWindowBorder.shared.movedWhileWaiting(check.window)
            }
        }
    }

    private func observe(_ check: Check, _ snapshot: WindowServerSnapshot?, _ displays: [Rect], retry: Bool, sampledAt: ContinuousClock.Instant) {
        let window = check.window
        let id = window.windowId
        guard TrayMenuModel.shared.isEnabled, window.lifeStatus == .alive, window.borderVisibility.canVerify,
              MacWindow.allWindowsMap[id] === window, MacApp.allAppsMap[window.app.pid] === window.macApp,
              window.macApp.nativeWindowId(of: id) == check.nativeId,
              let workspace, window.nodeWorkspace === workspace, workspace.isVisible, !window.isHiddenInCorner,
              workspace.workspaceMonitorInfo.visibleRect == display, displays.contains(display),
              !focusedBorderAppState.hiddenPids.contains(window.app.pid) else {
            window.cornerRestore = nil
            return
        }
        guard let snapshot else { return }
        switch snapshot.placement(for: window.app.pid, on: displays) {
            case .visible:
                guard window.macApp.canConfirmBorder(id, rect: snapshot.rect, sampledAt: sampledAt) else { return }
                window.cornerRestore = nil
                window.borderVisibility = .visible
                FocusedWindowBorder.shared.restored(window, rect: snapshot.rect)
                return
            case .unavailable: return
            case .offscreen: break
        }
        // Only move a window that is actually parked. An ordered-out window, a native Space or a transparent window
        // isn't a failed restore. Neither is a window the user is dragging.
        guard retry, !isLeftMouseButtonDown, !window.macApp.isAppHidden else { return }
        let frame: RequestedFrame
        switch window.windowParentCases {
            case .tilingContainer:
                guard let slot = window.borderLayoutRect else { return }
                frame = RequestedFrame(topLeft: slot.topLeftCorner, size: slot.size)
            case .floatingWindowsContainer:
                guard let floatingPosition else { return }
                frame = RequestedFrame(topLeft: floatingPosition, size: nil)
            default: return
        }
        window.macApp.retryCornerRestore(id, frame: frame, observed: snapshot.rect, sampledAt: sampledAt)
    }
}
