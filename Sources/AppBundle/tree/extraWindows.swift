import AppKit
import Common

enum ExtraWindowKind: Equatable {
    /// E.g. a second browser window or an email being written
    case other
    /// A call or a meeting. It floats on every workspace, docked in a corner
    case call
}

/// Words in the title of call and meeting windows
let callWindowTitlePattern = "meeting|call|huddle|webinar"

/// E.g. "Meeting join | Weekly sync | Microsoft Teams". Only the first part counts: a chat named "Team meeting" is
/// "Chat | Team meeting | Microsoft Teams"
func isCallTitle(_ title: String) -> Bool {
    let first = title.components(separatedBy: " | ").first ?? title
    return first.range(of: callWindowTitlePattern, options: [.regularExpression, .caseInsensitive]) != nil
}

/// Fork: a window that opens while its app already has a tiled window floats at its own size, centred over the tiles of
/// its workspace, so that the tiles stay as they are. Call windows of some apps float on every workspace instead, docked
/// in a corner. The app's first window follows the app's rules. Runs after the on-window-detected callbacks
@MainActor
func handleExtraWindow(_ window: Window, isTiledByTitleRule: Bool) async {
    if isStartup { return } // Windows that were open before AeroSpace started keep their place
    guard let workspace = window.nodeWorkspace, isOnWorkspace(window) else { return }
    let others = otherWindowsOfApp(window)
    if others.isEmpty { return } // The app's main window
    let appId = window.app.rawAppBundleId ?? ""
    let callsFollow = config.extraWindows.callsFollowApps.contains(appId)
    if callsFollow, isCallTitle((try? await window.getTitle(.nonCancellable)) ?? "") {
        await dockCallWindow(window)
        return
    }
    window.extraWindow = .other
    defer { if callsFollow { dockIfCallTitleLater(window) } }
    // An app that just launched opens the windows it had last time
    if (window.app as? MacApp)?.nsApp.launchDate.map({ $0.distance(to: .now) < 10 }) == true { return }
    guard window.parent is TilingContainer, !isTiledByTitleRule, !config.extraWindows.tileApps.contains(appId),
          others.contains(where: { $0.parent is TilingContainer || $0.prevTilingSlot != nil }) else { return }
    window.bindAsFloatingWindow(to: workspace)
    guard let size = (try? await window.getAxSize(.nonCancellable)) ?? window.lastFloatingSize else { return }
    place(window, centredFrame(size, in: workspace.workspaceMonitorInfo.visibleRectPaddedByOuterGaps), on: workspace)
}

/// Calls follow the user: they float on the focused workspace and on every workspace after it, docked in a corner
@MainActor
private func dockCallWindow(_ window: Window) async {
    guard isOnWorkspace(window) else { return } // E.g. closed while its title was read
    window.extraWindow = .call
    let workspace = globalFocus.workspace
    window.bindAsFloatingWindow(to: workspace)
    window.isSticky = true
    let area = workspace.workspaceMonitorInfo.visibleRectPaddedByOuterGaps
    let wanted = dockedCallSize(in: area)
    window.setAxFrame(nil, wanted)
    let size = (try? await window.getAxSize(.nonCancellable)) ?? wanted // The app may keep it bigger
    place(window, dockedCallFrame(size, in: area), on: workspace)
}

/// Some apps name a window only after it opens
@MainActor
private func dockIfCallTitleLater(_ window: Window) {
    if isUnitTest { return }
    let windowId = window.windowId
    let isFloating = window.isFloating
    Task.startUnstructured { @MainActor in
        for delay in [500, 1000, 1500, 3000] {
            try await Task.sleep(for: .milliseconds(delay))
            // Changed meanwhile, e.g. tiled from the window panel
            guard let window = Window.get(byId: windowId), window.extraWindow == .other, window.isFloating == isFloating, !window.isSticky else { return }
            guard isCallTitle((try? await window.getTitle(.nonCancellable)) ?? "") else { continue }
            guard let token: RunSessionGuard = .isServerEnabled else { return }
            try await runLightSession(.globalObserver("callWindowTitle"), token) { await dockCallWindow(window) }
            return
        }
    }
}

/// Tiled or floating on a workspace
@MainActor
private func isOnWorkspace(_ window: Window) -> Bool {
    window.nodeWorkspace != nil && (window.parent is TilingContainer || window.parent is FloatingWindowsContainer)
}

@MainActor
private func otherWindowsOfApp(_ window: Window) -> [Window] {
    let windows: [Window] = isUnitTest ? Workspace.all.flatMap(\.allLeafWindowsRecursive) : MacWindow.allWindows
    return windows.filter {
        $0 !== window && $0.app.pid == window.app.pid && $0.lifeStatus == .alive && !($0.parent is MacosPopupWindowsContainer)
    }
}

@MainActor
private func place(_ window: Window, _ rect: Rect, on workspace: Workspace) {
    if let window = window as? MacWindow {
        window.placeFloatingWindow(rect, on: workspace)
    } else {
        window.setAxFrame(rect.topLeftCorner, rect.size)
    }
}

/// At its own size, centred in `area`
func centredFrame(_ size: CGSize, in area: Rect) -> Rect {
    let width = min(size.width, area.width)
    let height = min(size.height, area.height)
    return Rect(
        topLeftX: (area.topLeftX + (area.width - width) / 2).rounded(),
        topLeftY: (area.topLeftY + (area.height - height) / 2).rounded(),
        width: width,
        height: height,
    )
}

/// Small, but big enough to see people
func dockedCallSize(in area: Rect) -> CGSize {
    CGSize(
        width: min(area.width, (area.width * 0.3).rounded().coerce(in: 420 ... 640)),
        height: min(area.height, (area.height * 0.35).rounded().coerce(in: 320 ... 480)),
    )
}

/// In the bottom-right corner of `area`
func dockedCallFrame(_ size: CGSize, in area: Rect) -> Rect {
    let width = min(size.width, area.width)
    let height = min(size.height, area.height)
    return Rect(topLeftX: area.maxX - width, topLeftY: area.maxY - height, width: width, height: height)
}

extension WindowDetectedCallback {
    /// A rule about the window's title tiles it
    var tilesByTitle: Bool {
        guard case .legacy(let matcher) = matcher, matcher.windowTitleRegexSubstring != nil else { return false }
        return run.hasLayoutTiling
    }
}

extension Shell<any Command> {
    fileprivate var hasLayoutTiling: Bool {
        switch self {
            case .empty: false
            case .cmd(let command): (command as? LayoutCommand)?.args.toggleBetween.val == [.tiling]
            case .pipe(let it), .and(let it), .or(let it), .seq(let it): it.contains { $0.hasLayoutTiling }
        }
    }
}
