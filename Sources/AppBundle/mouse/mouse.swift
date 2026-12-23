import AppKit
import Common

@MainActor var currentlyManipulatedWithMouseWindowId: OpaqueWindowId? = nil
@MainActor var manipulatedWithMousePressGeneration: UInt64? = nil
var isLeftMouseButtonDown: Bool { isTapLeftMouseButtonDown() }

@MainActor func markManipulatedWithMouse(_ windowId: OpaqueWindowId, pressGeneration: UInt64 = currentMousePressGeneration()) {
    currentlyManipulatedWithMouseWindowId = windowId
    manipulatedWithMousePressGeneration = pressGeneration
}

@MainActor func clearManipulatedWithMouse() {
    currentlyManipulatedWithMouseWindowId = nil
    manipulatedWithMousePressGeneration = nil
}

@MainActor
func isManipulatedWithMouse(_ window: Window) async throws -> Bool {
    if window.isHiddenInCorner || !isLeftMouseButtonDown { return false } // Don't allow to resize/move windows of hidden workspaces
    switch currentlyManipulatedWithMouseWindowId {
        // Checked when the drag started. Asking the app again for every move would wait for it, and an app is slow to
        // answer while its window is resized
        case window.windowId: return true
        case nil:
            if let window = window as? MacWindow, let nativeWindowId = window.macApp.nativeWindowId(of: window.windowId),
               nativeWindowId == windowGrabbedByEdge()
            {
                return true
            }
            return try await getNativeFocusedWindow(.cancellable) == window
        default: return false
    }
}

/// While the user drags the window that is in `currentlyManipulatedWithMouseWindowId`
@MainActor var isDraggingWindowWithMouse: Bool { currentlyManipulatedWithMouseWindowId != nil && isLeftMouseButtonDown }


/// Same motivation as in monitorFrameNormalized
var mouseLocation: Point { NSEvent.mouseLocation.asMyPoint.withYAxisFlipped }
