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

extension Window {
    @MainActor func borderGeometry(around rect: Rect, width: CGFloat) -> BorderGeometry {
        let display = rect.center.monitorApproximation.visibleRect
        var neighbors: [Rect] = []
        if !isFloating, !isFullscreen, let workspace = nodeWorkspace {
            for other in workspace.rootTilingContainer.allLeafWindowsRecursive where other !== self && other.lifeStatus == .alive {
                if let slot = other.lastAppliedLayoutPhysicalRect {
                    neighbors.append((other as? MacWindow)?.macApp.settledRect(other.windowId) ?? slot)
                }
            }
        }
        return BorderGeometry(around: rect, width: width, display: display, neighbors: neighbors)
    }
}
