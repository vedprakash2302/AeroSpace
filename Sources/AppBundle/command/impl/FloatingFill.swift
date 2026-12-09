import AppKit
import Common

/// A floating window that `fullscreen` made fill the screen, and where it was before: the next `fullscreen` puts it back.
/// Unlike a tiled window, a floating one doesn't stay fullscreen: it can be moved and resized like before
struct FloatingFill {
    /// Tells a fill from the next one
    let number: Int
    /// Relative to the visible area of the monitor, so that it fits another monitor too
    let previous: RelativeRect
    /// The frame that the window took, which can be smaller than the screen, e.g. for an app that keeps its size. Relative
    /// to the visible area of the monitor, and its size in points: a window that moves to another monitor keeps its size
    let filled: RelativeRect
    let filledSize: CGSize
    let noOuterGaps: Bool
}

@MainActor private var floatingFillCount = 0

/// The window still fills the screen as `fullscreen` left it. An app can keep it a bit smaller, e.g. to whole lines of text
func isStillFilled(_ current: Rect, filled: Rect) -> Bool {
    let slack: CGFloat = 40
    return abs(current.minX - filled.minX) <= slack && abs(current.minY - filled.minY) <= slack &&
        abs(current.maxX - filled.maxX) <= slack && abs(current.maxY - filled.maxY) <= slack
}

/// `current` fills the monitor whose visible area is `area` as `fill` left the window, on that monitor or on another one.
/// `target`: what `fullscreen` fills on this monitor
func isStillFilled(_ current: Rect, _ fill: FloatingFill, area: Rect, target: Rect) -> Bool {
    let scaled = fill.filled.toAbsolute(in: area)
    // Moved from another monitor at its size, where moving a floating window puts it. See: layoutFloatingWindow
    let moved = Rect(
        topLeftX: scaled.topLeftX.coerce(in: area.minX ... max(area.minX, area.maxX - fill.filledSize.width)),
        topLeftY: scaled.topLeftY.coerce(in: area.minY ... max(area.minY, area.maxY - fill.filledSize.height)),
        width: fill.filledSize.width,
        height: fill.filledSize.height,
    )
    return [scaled, moved, target].contains { isStillFilled(current, filled: $0) }
}

@MainActor private func fillTarget(_ monitor: any MonitorInfo, noOuterGaps: Bool) -> Rect {
    noOuterGaps ? monitor.visibleRect : monitor.visibleRectPaddedByOuterGaps
}

/// The floating window fills the screen, as `fullscreen` left it
@MainActor func isFilledFloatingWindow(_ window: Window) async -> Bool {
    guard window.parent is FloatingWindowsContainer, let fill = window.floatingFill, let workspace = window.nodeWorkspace,
          let rect = await floatingFrame(window, on: workspace)
    else { return false }
    let monitor = workspace.workspaceMonitorInfo
    return isStillFilled(rect, fill, area: monitor.visibleRect, target: fillTarget(monitor, noOuterGaps: fill.noOuterGaps))
}

/// `fullscreen` for a floating window: it fills the screen, or goes back to where it was
@MainActor func fillFloatingWindow(_ window: Window, _ isOn: Bool, on workspace: Workspace, noOuterGaps: Bool) async -> Bool {
    let monitor = workspace.workspaceMonitorInfo
    if isOn {
        guard let current = await floatingFrame(window, on: workspace) else { return false }
        let filled = fillTarget(monitor, noOuterGaps: noOuterGaps)
        floatingFillCount += 1
        let number = floatingFillCount
        let previous = RelativeRect(current, in: monitor.visibleRect)
        func fill(_ rect: Rect) -> FloatingFill {
            FloatingFill(number: number, previous: previous, filled: RelativeRect(rect, in: monitor.visibleRect), filledSize: rect.size, noOuterGaps: noOuterGaps)
        }
        window.floatingFill = fill(filled)
        placeFloating(window, filled, on: workspace)
        // Where the window went, unless it waits in a corner
        if let macWindow = window as? MacWindow, !macWindow.isHiddenInCorner {
            await MacApp.waitForFrames(of: [macWindow], timeout: .milliseconds(250))
        }
        let actual = await floatingFrame(window, on: workspace)
        // Unless it was filled again, or put back, meanwhile
        if let actual, window.floatingFill?.number == number { window.floatingFill = fill(actual) }
    } else {
        guard let fill = window.floatingFill else { return false }
        window.floatingFill = nil
        placeFloating(window, fill.previous.toAbsolute(in: monitor.visibleRect), on: workspace)
    }
    return true
}
