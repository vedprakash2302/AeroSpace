import AppKit
import Common
import os

/// Mission Control or App Exposé is shown. The window server tells the frames of the windows' thumbnails then, until they're
/// back in place: they aren't frames to keep. Asked at most every 100 ms, as it takes the list of all the windows
func isMissionControlShown() -> Bool {
    if isUnitTest { return false }
    let now = ContinuousClock.now
    if let cached = missionControlState.withLock({ $0 }), now - cached.checkedAt < .milliseconds(100) { return cached.isShown }
    let isShown = isMissionControlCoverOnScreen()
    missionControlState.withLock { $0 = (now, isShown) }
    return isShown
}

/// Same as ``windowServerRects``, but nothing while Mission Control is shown. Callers ask the apps instead then
func windowServerRectsOfUnscaledWindows(_ windowIds: [CGWindowID]) -> [CGWindowID: Rect] {
    isMissionControlShown() ? [:] : windowServerRects(windowIds)
}

private let missionControlState = OSAllocatedUnfairLock<(checkedAt: ContinuousClock.Instant, isShown: Bool)?>(initialState: nil)

/// The Dock covers every display with a window at the Dock's level while Mission Control is shown, also while it's going
/// away. The Dock itself is at that level too, but it's never as big as a display
private func isMissionControlCoverOnScreen() -> Bool {
    guard let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return false }
    var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard unsafe CGGetActiveDisplayList(count, &displays, &count) == .success else { return false }
    let displayBounds = displays.prefix(Int(count)).map { CGDisplayBounds($0) }
    let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
    return infos.contains { info in
        guard (info[kCGWindowOwnerName as String] as? String) == "Dock",
              (info[kCGWindowLayer as String] as? Int) == dockLevel,
              let dict = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: dict)
        else { return false }
        return displayBounds.contains { abs($0.minX - bounds.minX) < 1 && abs($0.minY - bounds.minY) < 1 && abs($0.width - bounds.width) < 1 && abs($0.height - bounds.height) < 1 }
    }
}
