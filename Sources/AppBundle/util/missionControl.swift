import AppKit
import Common
import os

/// Mission Control or App Exposé is shown. The window server tells the frames of the windows' thumbnails then, until they're
/// back in place: they aren't frames to keep. It takes the list of all the windows, so that it's shown is remembered for a
/// moment. That it isn't is never remembered: it can be shown any moment
func isMissionControlShown() -> Bool {
    if isUnitTest { return false }
    let now = ContinuousClock.now
    if let shownAt = missionControlShownAt.withLock({ $0 }), now - shownAt < .milliseconds(100) { return true }
    if !isMissionControlCoverOnScreen() { return false }
    missionControlShownAt.withLock { $0 = max($0 ?? now, now) }
    return true
}

/// Same as ``windowServerRects``, for frames to keep: nothing while Mission Control is shown. Callers ask the apps instead
/// then. Mission Control is checked before and after: its cover is on the screen for as long as the windows are scaled, so
/// frames that are taken between two checks that don't see it are the windows' own
func windowServerRectsOfUnscaledWindows(_ windowIds: [CGWindowID]) -> [CGWindowID: Rect] {
    if windowIds.isEmpty || isMissionControlShown() { return [:] }
    let rects = windowServerRects(windowIds)
    return isMissionControlShown() ? [:] : rects
}

private let missionControlShownAt = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)

/// The Dock covers every display with a window at the Dock's level while Mission Control is shown, also while it's going
/// away. The Dock itself is at that level too, but it's never as big as a display
private func isMissionControlCoverOnScreen() -> Bool {
    guard let infos = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return false }
    var count: UInt32 = 0
    guard unsafe CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return false }
    var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard unsafe CGGetActiveDisplayList(count, &displays, &count) == .success else { return false }
    return hasMissionControlCover(in: infos, displayBounds: displays.prefix(Int(count)).map { CGDisplayBounds($0) })
}

func hasMissionControlCover(in infos: [[String: Any]], displayBounds: [CGRect]) -> Bool {
    let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
    return infos.contains { info in
        guard (info[kCGWindowLayer as String] as? Int) == dockLevel,
              (info[kCGWindowOwnerName as String] as? String) == "Dock",
              let dict = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: dict)
        else { return false }
        return displayBounds.contains { abs($0.minX - bounds.minX) < 1 && abs($0.minY - bounds.minY) < 1 && abs($0.width - bounds.width) < 1 && abs($0.height - bounds.height) < 1 }
    }
}
