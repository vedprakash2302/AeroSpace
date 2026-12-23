import AppKit
import Common

/// A floating window that `fullscreen` made fill the screen, and where it was before: the next `fullscreen` puts it back.
/// Unlike a tiled window, a floating one doesn't stay fullscreen: it can be moved and resized like before. Once the user
/// does, e.g. with the mouse, `resize` or `center`, the fill is forgotten, and the next `fullscreen` fills the screen again.
/// See: forgetFloatingFill
struct FloatingFill {
    /// Relative to the visible area of the monitor, so that it fits another monitor too
    let previous: RelativeRect
    let filledAt: ContinuousClock.Instant
}

/// The user moved or resized the window
@MainActor func forgetFloatingFill(_ window: Window) {
    window.floatingFill = nil
}

/// Something else than AeroSpace moved or resized the window. Right after the fill, that's rather the fill itself, e.g.
/// a dialog that moves but keeps its size, or the window server still showing the window where it was
@MainActor func forgetFloatingFillChangedElsewhere(_ window: Window, now: ContinuousClock.Instant = .now) {
    guard let fill = window.floatingFill, now - fill.filledAt >= .seconds(1) else { return }
    window.floatingFill = nil
}

/// Asks the window server whether something else moved or resized the window since the fill. A notification about it can
/// be checked too early to tell: before the window server commits the frame
@MainActor func checkFloatingFill(_ window: Window) {
    guard window.floatingFill != nil, let window = window as? MacWindow, !window.isHiddenInCorner,
          window.macApp.needsWindowServerRectCheck(window.windowId), !isMissionControlShown()
    else { return }
    if window.macApp.windowFrameChanged(window.windowId) == .changed { forgetFloatingFillChangedElsewhere(window) }
}

/// The floating window fills the screen, as `fullscreen` left it
@MainActor func isFilledFloatingWindow(_ window: Window) -> Bool {
    window.parent is FloatingWindowsContainer && window.floatingFill != nil
}

/// `fullscreen` for a floating window: it fills the screen, or goes back to where it was
@MainActor func fillFloatingWindow(_ window: Window, _ isOn: Bool, on workspace: Workspace, noOuterGaps: Bool) async -> Bool {
    let monitor = workspace.workspaceMonitorInfo
    if isOn {
        guard let current = await floatingFrame(window, on: workspace) else { return false }
        window.floatingFill = FloatingFill(previous: RelativeRect(current, in: monitor.visibleRect), filledAt: .now)
        placeFloating(window, noOuterGaps ? monitor.visibleRectPaddedByBorder : monitor.visibleRectPaddedByOuterGaps, on: workspace, from: current)
    } else {
        guard let fill = window.floatingFill else { return false }
        window.floatingFill = nil
        placeFloating(window, fill.previous.toAbsolute(in: monitor.visibleRect), on: workspace)
    }
    return true
}
