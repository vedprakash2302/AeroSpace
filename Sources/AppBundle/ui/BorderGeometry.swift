import AppKit
import Common

/// The stroke is inside the overlay. Spend available space outside the target first; only the excess has to
/// be painted over the window. Never shrink a client's frame or push the neighboring tile to make room.
struct BorderGeometry: Equatable {
    let bounds: Rect
    let drawAbove: Bool

    init(around rect: Rect, width: CGFloat, display: Rect, neighbors: [Rect]) {
        var left = min(width, max(0, rect.minX - display.minX))
        var right = min(width, max(0, display.maxX - rect.maxX))
        var top = min(width, max(0, rect.minY - display.minY))
        var bottom = min(width, max(0, display.maxY - rect.maxY))
        for other in neighbors {
            // Only adjacent tiles constrain a side. In particular, a tab stacked under an accordion window
            // isn't a neighbor. Allow for AX rounding two fractional slots onto the same pixel.
            if other.minY < rect.maxY, other.maxY > rect.minY {
                if other.maxX <= rect.minX + 1 { left = min(left, max(0, rect.minX - other.maxX)) }
                if other.minX >= rect.maxX - 1 { right = min(right, max(0, other.minX - rect.maxX)) }
            }
            if other.minX < rect.maxX, other.maxX > rect.minX {
                if other.maxY <= rect.minY + 1 { top = min(top, max(0, rect.minY - other.maxY)) }
                if other.minY >= rect.maxY - 1 { bottom = min(bottom, max(0, other.minY - rect.maxY)) }
            }
        }
        bounds = Rect(topLeftX: rect.minX - left, topLeftY: rect.minY - top,
                      width: rect.width + left + right, height: rect.height + top + bottom)
        drawAbove = min(left, right, top, bottom) < width
    }
}

/// The border can only follow a resized window: it gets there a frame later. The stroke makes up for a step of the window,
/// so that in between an edge that grows doesn't cover it, and an edge that shrinks doesn't leave a gap
struct ResizeSlack: Equatable {
    var left: CGFloat = 0
    var right: CGFloat = 0
    var top: CGFloat = 0
    var bottom: CGFloat = 0
    /// Added to the width of the stroke. The part that the window doesn't need yet is hidden behind it
    var stroke: CGFloat = 0

    static let none = ResizeSlack()
    /// The window can jump away and show all of it. More than this would be a flash
    static let maxExtra: CGFloat = 6
    /// Bigger steps, or ones that are farther apart, are jumps. They don't predict the next step
    static let maxStep: CGFloat = 40
    static let maxInterval: Duration = .milliseconds(50)

    /// The next step is expected to be like the last one
    static func after(step old: Rect, _ new: Rect, interval: Duration) -> ResizeSlack {
        let steps = [old.minX - new.minX, new.maxX - old.maxX, old.minY - new.minY, new.maxY - old.maxY]
        let biggest = steps.map(abs).max() ?? 0
        if interval > maxInterval || biggest > maxStep { return .none }
        return ResizeSlack(
            left: min(maxExtra, max(0, steps[0])),
            right: min(maxExtra, max(0, steps[1])),
            top: min(maxExtra, max(0, steps[2])),
            bottom: min(maxExtra, max(0, steps[3])),
            stroke: min(maxExtra, 2 * biggest), // Two steps can land in one frame
        )
    }

    /// Without another step by then, the window has stopped
    static func duration(interval: Duration) -> Duration { max(.milliseconds(16), interval * 1.5) }
}

extension Window {
    /// `isResizing`: the neighbors follow a dragged edge late. They can't constrain the border until they catch up
    @MainActor func borderGeometry(around rect: Rect, width: CGFloat, isResizing: Bool = false) -> BorderGeometry {
        let display = rect.center.monitorApproximation.visibleRect
        var neighbors: [Rect] = []
        if !isResizing, !isFloating, !isFullscreen, let workspace = nodeWorkspace {
            for other in workspace.rootTilingContainer.allLeafWindowsRecursive where other !== self && other.lifeStatus == .alive {
                if let slot = other.lastAppliedLayoutPhysicalRect {
                    neighbors.append((other as? MacWindow)?.macApp.settledRect(other.windowId) ?? slot)
                }
            }
        }
        return BorderGeometry(around: rect, width: width, display: display, neighbors: neighbors)
    }
}
