import AppKit
import Common
import CoreGraphics

// MARK: - In-memory Keep Live state

/// Windows explicitly kept live by the user (`keep-live on` / Window Panel / shortcut), so stopping an automatic
/// screen share never drops an explicit manual Keep Live toggle
@MainActor private var manuallyKeptLiveWindowIds: Set<OpaqueWindowId> = []

/// Windows currently auto-detected as screen-shared (via macOS sharing pill or Microsoft Teams red border)
@MainActor private var autoDetectedSharedWindowIds: Set<OpaqueWindowId> = []

/// Auto-detected shared windows that the user explicitly turned off / ignored for the current sharing session.
/// Automatically cleared once the sharing indicator disappears so future shares auto-detect fresh again
@MainActor private var suppressedAutoSharedWindowIds: Set<OpaqueWindowId> = []

@MainActor private var lastAutoDetectRefreshAt: ContinuousClock.Instant? = nil
private let autoDetectRefreshTtl: Duration = .milliseconds(50)

@MainActor func resetKeepLiveState() {
    manuallyKeptLiveWindowIds = []
    autoDetectedSharedWindowIds = []
    suppressedAutoSharedWindowIds = []
    lastAutoDetectRefreshAt = nil
}

@MainActor func clearKeepLiveState(forClosedWindowId windowId: OpaqueWindowId) {
    manuallyKeptLiveWindowIds.remove(windowId)
    autoDetectedSharedWindowIds.remove(windowId)
    suppressedAutoSharedWindowIds.remove(windowId)
}

/// Drops manual Keep Live and suppresses any active auto-detection for all windows of `pid` after an explicit native hide (Cmd-H)
@MainActor func clearKeepLiveStateForNativeHide(pid: pid_t) {
    for window in Workspace.all.flatMap(\.allLeafWindowsRecursive) where window.app.pid == pid {
        manuallyKeptLiveWindowIds.remove(window.windowId)
        if autoDetectedSharedWindowIds.contains(window.windowId) {
            suppressedAutoSharedWindowIds.insert(window.windowId)
        }
    }
}

@MainActor func startKeepingWindowLive(_ window: Window) {
    manuallyKeptLiveWindowIds.insert(window.windowId)
    suppressedAutoSharedWindowIds.remove(window.windowId)
    if window.scratchpad != nil {
        clearTiledPopupHiddenForInvisibleWorkspace(pid: window.app.pid)
    }
    if let macWindow = window as? MacWindow, macWindow.isHiddenInCorner, macWindow.isFloating {
        _ = macWindow.unhideFromCorner()
    }
    eventLog("Window \(window.logDescription) kept live")
}

@MainActor func stopKeepingWindowLive(
    window: Window,
    showHud: Bool,
    monitor: MonitorInfo? = nil,
    frontmostPid: pid_t? = nil,
) {
    let wasAutoDetected = autoDetectedSharedWindowIds.contains(window.windowId)
    let wasManual = manuallyKeptLiveWindowIds.remove(window.windowId) != nil
    if wasAutoDetected {
        suppressedAutoSharedWindowIds.insert(window.windowId)
    }
    guard wasManual || wasAutoDetected else { return }
    eventLog("Window \(window.logDescription) no longer kept live")
    let hudMonitor = monitor ?? window.nodeWorkspace?.workspaceMonitorInfo ?? globalFocus.workspace.workspaceMonitorInfo
    if window.scratchpad != nil {
        let staysVisible = window.app.isPopupKeptOpen
            || isPopupAppEffectivelyFocused(pid: window.app.pid, app: window.app, frontmostPid: frontmostPid)
        if !staysVisible {
            hidePopupAppIfInactive(window.app, reason: "keep-live turned off", frontmostPid: frontmostPid)
        } else if showHud {
            if !window.app.isPopupKeptOpenOnAnyWorkspace {
                showReturnedToPopupHud(appName: window.app.displayName, on: hudMonitor)
            } else {
                showStoppedKeepingLiveHud(appName: window.app.displayName, wasAutoDetected: wasAutoDetected, on: hudMonitor)
            }
        }
    } else if showHud {
        showStoppedKeepingLiveHud(appName: window.app.displayName, wasAutoDetected: wasAutoDetected, on: hudMonitor)
    }
}

@MainActor func stopKeepingWindowLive(windowId: OpaqueWindowId, frontmostPid: pid_t? = nil) {
    guard let window = Window.get(byId: windowId) else {
        clearKeepLiveState(forClosedWindowId: windowId)
        return
    }
    stopKeepingWindowLive(
        window: window,
        showHud: isInteractiveUserAction,
        monitor: globalFocus.workspace.workspaceMonitorInfo,
        frontmostPid: frontmostPid,
    )
}

@MainActor private func showStoppedKeepingLiveHud(appName: String, wasAutoDetected: Bool, on monitor: MonitorInfo?) {
    PopupStatusHud.shared.show(
        symbol: "record.circle",
        title: "\(appName) no longer kept live",
        subtitle: wasAutoDetected ? "Ignored until sharing restarts" : nil,
        on: monitor,
    )
}

// MARK: - Predicates

extension Window {
    /// Whether `self` is in a live, unhidden, non-minimized state where Keep Live applies
    @MainActor var isPresentForKeepLive: Bool {
        lifeStatus != .dead
            && !(parent is MacosMinimizedWindowsContainer)
            && !(parent is MacosPopupWindowsContainer)
            && !app.isAppHidden
    }

    @MainActor var isManuallyKeptLive: Bool {
        manuallyKeptLiveWindowIds.contains(windowId)
    }

    @MainActor var isAutoDetectedShared: Bool {
        autoDetectedSharedWindowIds.contains(windowId) && !suppressedAutoSharedWindowIds.contains(windowId)
    }

    /// Whether `self` must stay live and unhidden across app and workspace switches without changing its layout
    @MainActor var isKeptLive: Bool {
        isPresentForKeepLive && (isManuallyKeptLive || isAutoDetectedShared)
    }
}

extension AbstractApp {
    /// Whether any present window of this pop-up app is currently kept live (manually or auto-detected)
    @MainActor var hasKeptLivePopupWindow: Bool {
        guard !config.scratchpads.isEmpty, !isAppHidden else { return false }
        return Workspace.all.flatMap(\.allLeafWindowsRecursive).contains {
            $0.app.pid == pid && $0.scratchpad != nil && $0.isKeptLive
        }
    }
}

// MARK: - Automatic screen-sharing detection

struct CgWindowSnapshot {
    let windowId: CGWindowID
    let pid: pid_t
    let ownerName: String
    let name: String
    let layer: Int
    let isOnScreen: Bool
    let alpha: Double
    let bounds: Rect
}

/// Refreshes `autoDetectedSharedWindowIds` from the WindowServer window list. Uses a fast `optionOnScreenOnly` pass
/// first (~0.4 ms) and only queries `optionAll` (~3.5 ms) when a small on-screen sharing pill candidate is present
@MainActor @discardableResult func refreshAutoDetectedSharedWindows(force: Bool = false) -> Bool {
    if isUnitTest || isDraggingWindowWithMouse || isScreenLocked() { return false }
    let now = ContinuousClock.now
    if !force, let last = lastAutoDetectRefreshAt, last.duration(to: now) < autoDetectRefreshTtl {
        return false
    }
    lastAutoDetectRefreshAt = now

    var managedNativeToOpaque: [CGWindowID: OpaqueWindowId] = [:]
    for window in MacWindow.allWindows where window.lifeStatus != .dead {
        if let nativeId = window.macApp.nativeWindowId(of: window.windowId) {
            managedNativeToOpaque[nativeId] = window.windowId
        }
    }
    let managedNativeIds = Set(managedNativeToOpaque.keys)
    let onScreenWindows = cgWindowSnapshots(options: [.optionOnScreenOnly, .excludeDesktopElements])
    let onScreenOpaqueIds = Set(onScreenWindows.compactMap { managedNativeToOpaque[$0.windowId] })

    let detectedNativeIds: Set<CGWindowID>
    if hasPotentialSharingPillCandidate(in: onScreenWindows, managedNativeWindowIds: managedNativeIds) {
        let allWindows = cgWindowSnapshots(options: [.optionAll])
        detectedNativeIds = detectSharedNativeWindowIds(from: allWindows, managedNativeWindowIds: managedNativeIds)
    } else {
        detectedNativeIds = detectSharedNativeWindowIds(from: onScreenWindows, managedNativeWindowIds: managedNativeIds)
    }
    let detectedOpaqueIds = Set(detectedNativeIds.compactMap { managedNativeToOpaque[$0] })
    return applyAutoDetectedSharedWindows(detectedWindowIds: detectedOpaqueIds, onScreenWindowIds: onScreenOpaqueIds)
}

/// Pure state transition for auto-detected shared windows, separated from WindowServer queries for unit testing.
/// Preserves previously auto-detected windows that are currently on another macOS Space (`!onScreenWindowIds.contains`),
/// clears suppression when a share ends, and hides pop-up apps that stopped sharing while unfocused
@MainActor @discardableResult func applyAutoDetectedSharedWindows(
    detectedWindowIds: Set<OpaqueWindowId>,
    onScreenWindowIds: Set<OpaqueWindowId>,
    frontmostPid: pid_t? = nil,
) -> Bool {
    // Prune closed or dead windows across all keep-live sets
    let isAliveInModel: (OpaqueWindowId) -> Bool = { id in
        guard let window = Window.get(byId: id) else { return false }
        return window.lifeStatus != .dead
    }
    manuallyKeptLiveWindowIds = manuallyKeptLiveWindowIds.filter(isAliveInModel)
    autoDetectedSharedWindowIds = autoDetectedSharedWindowIds.filter(isAliveInModel)
    suppressedAutoSharedWindowIds = suppressedAutoSharedWindowIds.filter(isAliveInModel)

    let previousEffectiveAuto = autoDetectedSharedWindowIds.subtracting(suppressedAutoSharedWindowIds)

    var newAutoDetected = detectedWindowIds.filter { id in
        guard let window = Window.get(byId: id) else { return false }
        return window.isPresentForKeepLive
    }
    // If the user switched to another macOS Space (e.g. a native fullscreen app), Space 1's windows and indicators are
    // both off-screen; preserve previously auto-detected windows until they are on-screen again
    for id in autoDetectedSharedWindowIds where !newAutoDetected.contains(id) {
        guard !onScreenWindowIds.contains(id),
              let window = Window.get(byId: id),
              window.isPresentForKeepLive
        else { continue }
        newAutoDetected.insert(id)
    }

    autoDetectedSharedWindowIds = newAutoDetected
    // Once a window stops being shared, clear any earlier suppression so future shares auto-detect fresh again
    suppressedAutoSharedWindowIds.formIntersection(newAutoDetected)

    let newEffectiveAuto = autoDetectedSharedWindowIds.subtracting(suppressedAutoSharedWindowIds)
    let added = newEffectiveAuto.subtracting(previousEffectiveAuto)
    let removed = previousEffectiveAuto.subtracting(newEffectiveAuto)

    for id in added {
        if let window = Window.get(byId: id) {
            eventLog("Auto-detected shared window \(window.logDescription) — keeping live")
        }
    }
    for id in removed {
        guard let window = Window.get(byId: id) else { continue }
        eventLog("Shared window \(window.logDescription) stopped sharing")
        if window.scratchpad != nil && !window.isKeptLive {
            hidePopupAppIfInactive(window.app, reason: "screen sharing ended", frontmostPid: frontmostPid)
        }
    }

    return !added.isEmpty || !removed.isEmpty
}

/// Fast check on `optionOnScreenOnly` windows to determine whether we need the fuller `optionAll` snapshot to verify a
/// macOS `ThemeWidgetControlViewService` sharing pill (whose service layer reports `isOnScreen = false`)
func hasPotentialSharingPillCandidate(
    in onScreenWindows: [CgWindowSnapshot],
    managedNativeWindowIds: Set<CGWindowID>,
) -> Bool {
    guard !managedNativeWindowIds.isEmpty else { return false }
    var managedByPid: [pid_t: [CgWindowSnapshot]] = [:]
    for w in onScreenWindows where w.layer == 0 && w.isOnScreen && managedNativeWindowIds.contains(w.windowId) {
        managedByPid[w.pid, default: []].append(w)
    }
    if managedByPid.isEmpty { return false }
    return onScreenWindows.contains { w in
        guard w.layer == 0, w.isOnScreen, w.alpha > 0,
              !managedNativeWindowIds.contains(w.windowId),
              isMacOsSharingPillSize(w.bounds),
              let candidates = managedByPid[w.pid]
        else { return false }
        return candidates.contains { isPillInTopLeft(pill: w.bounds, of: $0.bounds) }
    }
}

/// Identifies currently shared managed windows from a front-to-back WindowServer snapshot using two empirical signals:
/// 1. Microsoft Teams red sharing border (`Microsoft Teams*` `"Sharing Indicator"` matching the shared window's bounds)
/// 2. Universal macOS window sharing pill (`ThemeWidgetControlViewService` paired with an on-screen `layer=0` pill host
///    window on the shared app's exact PID inset inside the shared window's top-left corner)
func detectSharedNativeWindowIds(
    from windows: [CgWindowSnapshot],
    managedNativeWindowIds: Set<CGWindowID>,
) -> Set<CGWindowID> {
    guard !managedNativeWindowIds.isEmpty else { return [] }
    let indexedManaged: [(index: Int, window: CgWindowSnapshot)] = windows.enumerated().compactMap { index, w in
        guard w.layer == 0, w.isOnScreen, managedNativeWindowIds.contains(w.windowId) else { return nil }
        return (index, w)
    }
    if indexedManaged.isEmpty { return [] }

    var shared: Set<CGWindowID> = []

    // Signal 1: Microsoft Teams red sharing border overlay ("Sharing Indicator")
    for (indicatorIndex, indicator) in windows.enumerated() {
        guard indicator.layer == 0,
              indicator.isOnScreen,
              indicator.alpha > 0,
              indicator.ownerName.hasPrefix("Microsoft Teams"),
              indicator.name == "Sharing Indicator",
              indicator.bounds.width >= 50,
              indicator.bounds.height >= 50
        else { continue }

        let matching = indexedManaged.filter { boundsMatch($0.window.bounds, indicator.bounds, tolerance: 8) }
        if let behind = matching.first(where: { $0.index > indicatorIndex }) {
            shared.insert(behind.window.windowId)
        } else if let closest = matching.min(by: { boundsDelta($0.window.bounds, indicator.bounds) < boundsDelta($1.window.bounds, indicator.bounds) }) {
            shared.insert(closest.window.windowId)
        }
    }

    // Signal 2: Universal macOS window-sharing pill (ThemeWidgetControlViewService + same-PID on-screen pill host)
    let servicePills = windows.filter { w in
        w.ownerName == "ThemeWidgetControlViewService"
            && w.layer == 0
            && w.alpha > 0
            && isMacOsSharingPillSize(w.bounds)
    }
    if !servicePills.isEmpty {
        for (hostIndex, host) in windows.enumerated() {
            guard host.layer == 0,
                  host.isOnScreen,
                  host.alpha > 0,
                  !managedNativeWindowIds.contains(host.windowId),
                  isMacOsSharingPillSize(host.bounds),
                  servicePills.contains(where: { $0.pid != host.pid && boundsMatch($0.bounds, host.bounds, tolerance: 2) })
            else { continue }

            let matching = indexedManaged.filter {
                $0.window.pid == host.pid && isPillInTopLeft(pill: host.bounds, of: $0.window.bounds)
            }
            if let behind = matching.first(where: { $0.index > hostIndex }) {
                shared.insert(behind.window.windowId)
            } else if let closest = matching.min(by: { abs($0.index - hostIndex) < abs($1.index - hostIndex) }) {
                shared.insert(closest.window.windowId)
            }
        }
    }

    return shared
}

private func isMacOsSharingPillSize(_ bounds: Rect) -> Bool {
    bounds.width >= 30 && bounds.width <= 140 && bounds.height >= 12 && bounds.height <= 40
}

private func boundsMatch(_ a: Rect, _ b: Rect, tolerance: CGFloat) -> Bool {
    abs(a.topLeftX - b.topLeftX) <= tolerance
        && abs(a.topLeftY - b.topLeftY) <= tolerance
        && abs(a.width - b.width) <= tolerance
        && abs(a.height - b.height) <= tolerance
}

private func boundsDelta(_ a: Rect, _ b: Rect) -> CGFloat {
    abs(a.topLeftX - b.topLeftX)
        + abs(a.topLeftY - b.topLeftY)
        + abs(a.width - b.width)
        + abs(a.height - b.height)
}

private func isPillInTopLeft(pill: Rect, of window: Rect) -> Bool {
    window.width >= 100
        && window.height >= 60
        && pill.topLeftX >= window.topLeftX - 4
        && pill.topLeftY >= window.topLeftY - 4
        && pill.topLeftX <= window.topLeftX + 120
        && pill.topLeftY <= window.topLeftY + 80
        && pill.maxX <= window.maxX + 4
        && pill.maxY <= window.maxY + 4
}

private func cgWindowSnapshots(options: CGWindowListOption) -> [CgWindowSnapshot] {
    guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
        return []
    }
    return list.compactMap { info in
        guard let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
              let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
              let cgRect = CGRect(dictionaryRepresentation: boundsDict)
        else { return nil }
        let ownerName = info[kCGWindowOwnerName as String] as? String ?? ""
        let name = info[kCGWindowName as String] as? String ?? ""
        let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
        let isOnScreen = (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
        let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0
        return CgWindowSnapshot(
            windowId: id,
            pid: pid,
            ownerName: ownerName,
            name: name,
            layer: layer,
            isOnScreen: isOnScreen,
            alpha: alpha,
            bounds: Rect(topLeftX: cgRect.minX, topLeftY: cgRect.minY, width: cgRect.width, height: cgRect.height),
        )
    }
}
