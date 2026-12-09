import AppKit
import Common

/// A floating window that `fullscreen` made fill the screen, and where it was before: the next `fullscreen` puts it back.
/// Unlike a tiled window, a floating one doesn't stay fullscreen: it can be moved and resized like before
struct FloatingFill {
    /// Relative to the visible area of the monitor, so that it fits another monitor too
    let previous: RelativeRect
    let filled: Rect
}

/// The window still fills the screen as `fullscreen` left it. An app can keep it a bit smaller, e.g. to whole lines of text
func isStillFilled(_ current: Rect, filled: Rect) -> Bool {
    let slack: CGFloat = 40
    return abs(current.minX - filled.minX) <= slack && abs(current.minY - filled.minY) <= slack &&
        abs(current.maxX - filled.maxX) <= slack && abs(current.maxY - filled.maxY) <= slack
}

/// The floating window fills the screen, as `fullscreen` left it
@MainActor func isFilledFloatingWindow(_ window: Window) async -> Bool {
    guard window.parent is FloatingWindowsContainer, let fill = window.floatingFill, let workspace = window.nodeWorkspace,
          let rect = await floatingFrame(window, on: workspace)
    else { return false }
    return isStillFilled(rect, filled: fill.filled)
}

/// `fullscreen` for a floating window: it fills the screen, or goes back to where it was
@MainActor func fillFloatingWindow(_ window: Window, _ isOn: Bool, on workspace: Workspace, noOuterGaps: Bool) async -> Bool {
    let monitor = workspace.workspaceMonitorInfo
    if isOn {
        guard let current = await floatingFrame(window, on: workspace) else { return false }
        let filled = noOuterGaps ? monitor.visibleRect : monitor.visibleRectPaddedByOuterGaps
        window.floatingFill = FloatingFill(previous: RelativeRect(current, in: monitor.visibleRect), filled: filled)
        placeFloating(window, filled, on: workspace)
    } else {
        guard let fill = window.floatingFill else { return false }
        window.floatingFill = nil
        placeFloating(window, fill.previous.toAbsolute(in: monitor.visibleRect), on: workspace)
    }
    return true
}
