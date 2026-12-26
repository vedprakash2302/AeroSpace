import AppKit
import Common

struct FocusAppCommand: Command {
    let args: FocusAppCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        let query = args.app.val
        let request = PopupHandoff.newRequest()
        guard let nsApp = findRunningAppForFocusApp(query) else {
            if args.noLaunch { return .fail(io.err("App '\(query)' is not running")) }
            env.appSwitch?.action = .launch
            guard let url = findAppUrlForFocusApp(query) else { return .fail(io.err("Can't find app '\(query)'")) }
            clearSuppressedFallbackAfterPopupHide()
            if let bundleId = Bundle(url: url)?.bundleIdentifier, isScratchpadBundleId(bundleId, in: config.scratchpads) {
                markScratchpadAppLaunched(bundleId)
            }
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
            return .succ
        }
        let pid = nsApp.processIdentifier
        if let scratchpad = config.scratchpads.values.first(where: { $0.appId == nsApp.bundleIdentifier }) {
            let registered = try? await MacApp.getOrRegister(nsApp)
            guard PopupHandoff.isCurrent(request, shortcut: env.appSwitch, at: .appLookup) else { return .succ }
            guard let macApp = registered,
                  let window = macApp.keptOpenPopupWindowCandidate ?? macApp.scratchpadWindowCandidate
            else {
                env.appSwitch?.expectActivation(pid, action: .reopen)
                clearSuppressedFallbackAfterPopupHide()
                markScratchpadAppLaunched(scratchpad.appId)
                MacApp.reopenOrActivateNow(nsApp)
                return .succ
            }
            clearSuppressedFallbackAfterPopupHide()
            resetClosedWindowsCache()
            if shouldFocusPopupWindowInPlace(window) {
                guard await focusPopupWindowInPlace(window, nsApp: nsApp, hideOtherPopups: false, appSwitch: env.appSwitch) else {
                    return .fail(io.err("Failed to unhide '\(query)'"))
                }
                return .succ
            }
            let focusBefore = globalFocus.windowOrNil
            env.appSwitch?.expectActivation(pid, action: .show)
            guard await showAndFocusScratchpadWindow(window, scratchpad, to: globalFocus.workspace) else {
                if !PopupHandoff.isCurrent(request, shortcut: env.appSwitch, at: .popupPlacement) { return .succ }
                return .fail(io.err("Failed to unhide '\(query)'"))
            }
            // Unlike the scratchpad command, it never hides the app
            if focusBefore == globalFocus.windowOrNil && !nsApp.isActive { window.nativeFocus() }
            return .succ
        }
        env.appSwitch?.expectActivation(pid, action: .focus)
        if nsApp.isHidden {
            guard !nsApp.isTerminated else {
                return .fail(io.err("App '\(query)' is not running"))
            }
            MacApp.allAppsMap[pid]?.setOptimisticHidden(false)
            // NSRunningApplication.unhide() returns false from a background accessory app even when it succeeds
            _ = nsApp.unhide()
            // Its windows come back to their workspaces before one of them is chosen
            try? await syncWindowsOfApp(pid: pid, isHidden: false)
            guard PopupHandoff.isCurrent(request, shortcut: env.appSwitch, at: .unhide) else { return .succ }
        }
        let macApp = try? await MacApp.getOrRegister(nsApp)
        guard PopupHandoff.isCurrent(request, shortcut: env.appSwitch, at: .appLookup) else { return .succ }

        let windows = MacWindow.allWindows.filter { $0.app.pid == pid && $0.isFocusAppCandidate }
        let candidates = windows.map(\.focusAppWindowCandidate)
        let focus = globalFocus
        let chosenId = selectWindowForFocusApp(
            candidates,
            lastFocusedId: macApp?.lastFocusedNativeWindowOpaqueId,
            currentFocusId: focus.windowOrNil?.windowId,
            focusedWorkspaceName: focus.workspace.name,
            cycle: args.cycle,
        )
        guard let chosenId, let window = windows.first(where: { $0.windowId == chosenId }) else {
            env.appSwitch?.action = .reopen
            clearSuppressedFallbackAfterPopupHide()
            MacApp.reopenOrActivateNow(nsApp)
            return .succ
        }
        if window.parent is MacosMinimizedWindowsContainer {
            env.appSwitch?.action = .unminimize
            window.setNativeMinimized(false)
            MacApp.activateNow(nsApp)
            return .succ
        }
        let focusBefore = focus.windowOrNil
        let ok = window.focusWindow()
        // If the focus changed, the session focuses the window natively once the incoming windows are in place and the
        // outgoing ones are asked to hide. See: PendingNativeFocus.
        // Otherwise, the app may be behind an unmanaged one (e.g. Spotlight). If it's in front already, there's nothing to do
        if focusBefore == globalFocus.windowOrNil && NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            window.nativeFocus()
        }
        return .from(bool: ok)
    }
}

struct FocusAppRunningAppCandidate: Equatable {
    let pid: pid_t
    let bundleId: String?
    let name: String?
    let hasManagedWindows: Bool
    let isRegularPolicy: Bool
}

/// Exact bundle ID beats case-insensitive bundle ID beats case-insensitive name. Among apps that match equally well, apps
/// with windows come first (not their background helpers), then regular apps
func selectRunningAppForFocusApp(_ query: String, _ candidates: [FocusAppRunningAppCandidate]) -> FocusAppRunningAppCandidate? {
    func tier(_ app: FocusAppRunningAppCandidate) -> Int? {
        if app.bundleId == query { return 0 }
        if let bundleId = app.bundleId, bundleId.caseInsensitiveCompare(query) == .orderedSame { return 1 }
        if let name = app.name, name.caseInsensitiveCompare(query) == .orderedSame { return 2 }
        return nil
    }
    let ranked = candidates.enumerated().compactMap { index, app in
        tier(app).map { (app: app, rank: [$0, app.hasManagedWindows ? 0 : 1, app.isRegularPolicy ? 0 : 1, index]) }
    }
    return ranked.min { $0.rank.lexicographicallyPrecedes($1.rank) }?.app
}

struct FocusAppWindowCandidate: Equatable {
    let windowId: OpaqueWindowId
    /// Focusable in AeroSpace: neither minimized, nor a window of a hidden app
    let isWorkspaceBound: Bool
    let isMinimized: Bool
    let workspaceName: String?
}

/// `nil` if the app has no window to focus
func selectWindowForFocusApp(
    _ candidates: [FocusAppWindowCandidate],
    lastFocusedId: OpaqueWindowId?,
    currentFocusId: OpaqueWindowId?,
    focusedWorkspaceName: String,
    cycle: Bool,
) -> OpaqueWindowId? {
    let workspaceBound = candidates.filter(\.isWorkspaceBound).sorted { $0.windowId.rawId < $1.windowId.rawId }
    if let currentFocusId, let index = workspaceBound.firstIndex(where: { $0.windowId == currentFocusId }) {
        // Already focused. Never hide
        if !cycle || workspaceBound.count < 2 { return currentFocusId }
        return workspaceBound[(index + 1) % workspaceBound.count].windowId
    }
    if let lastFocusedId, workspaceBound.contains(where: { $0.windowId == lastFocusedId }) { return lastFocusedId }
    if let window = workspaceBound.first(where: { $0.workspaceName == focusedWorkspaceName }) { return window.windowId }
    if let window = workspaceBound.first { return window.windowId }
    return candidates.filter { $0.isMinimized && !$0.isWorkspaceBound }.min { $0.windowId.rawId < $1.windowId.rawId }?.windowId
}

/// Whether an app bundle that isn't running is the one asked for. See: findAppUrlForFocusApp
func appBundleMatchesFocusAppQuery(
    _ query: String,
    basename: String,
    bundleId: String?,
    displayName: String?,
    bundleName: String?,
) -> Bool {
    [basename, bundleId, displayName, bundleName].contains { $0?.caseInsensitiveCompare(query) == .orderedSame }
}

/// Whether a running app is the one asked for. See: selectRunningAppForFocusApp
func matchesFocusAppQuery(_ query: String, bundleId: String?, name: String?) -> Bool {
    [bundleId, name].contains { $0?.caseInsensitiveCompare(query) == .orderedSame }
}

@MainActor
private func findRunningAppForFocusApp(_ query: String) -> NSRunningApplication? {
    let pidsWithWindows = MacWindow.allWindows
        .filter { $0.lifeStatus == .alive && !($0.parent is MacosPopupWindowsContainer) }
        .map(\.app.pid)
        .toSet()
    // Fast path: check already-registered apps in memory first so hotkeys don't scan all running macOS processes. Only
    // the apps that match are asked whether they are still running and for their activation policy: every question is a
    // call to another process
    let knownApps = MacApp.allAppsMap.values.filter {
        matchesFocusAppQuery(query, bundleId: $0.rawAppBundleId, name: $0.name) && !$0.nsApp.isTerminated && $0.pid != myPid
    }
    let knownCandidates = knownApps.map {
        FocusAppRunningAppCandidate(
            pid: $0.pid,
            bundleId: $0.rawAppBundleId,
            name: $0.name,
            hasManagedWindows: pidsWithWindows.contains($0.pid),
            isRegularPolicy: $0.nsApp.activationPolicy == .regular,
        )
    }
    if let chosen = selectRunningAppForFocusApp(query, knownCandidates),
       chosen.hasManagedWindows,
       let matched = knownApps.first(where: { $0.pid == chosen.pid })
    {
        return matched.nsApp
    }
    let apps = NSWorkspace.shared.runningApplications.filter {
        matchesFocusAppQuery(query, bundleId: $0.bundleIdentifier, name: $0.localizedName) && !$0.isTerminated && $0.processIdentifier != myPid
    }
    let candidates = apps.map {
        FocusAppRunningAppCandidate(
            pid: $0.processIdentifier,
            bundleId: $0.bundleIdentifier,
            name: $0.localizedName,
            hasManagedWindows: pidsWithWindows.contains($0.processIdentifier),
            isRegularPolicy: $0.activationPolicy == .regular,
        )
    }
    guard let chosen = selectRunningAppForFocusApp(query, candidates) else { return nil }
    return apps.first { $0.processIdentifier == chosen.pid }
}

private func findAppUrlForFocusApp(_ query: String) -> URL? {
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: query) { return url }
    let fileManager = FileManager.default
    let dirs = [
        URL(filePath: "/Applications"),
        URL(filePath: "/System/Applications"),
        URL(filePath: "/System/Applications/Utilities"),
        fileManager.homeDirectoryForCurrentUser.appending(path: "Applications"),
    ]
    for dir in dirs {
        let urls = (try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where url.pathExtension == "app" {
            let info = Bundle(url: url)?.infoDictionary
            let matches = appBundleMatchesFocusAppQuery(
                query,
                basename: url.deletingPathExtension().lastPathComponent,
                bundleId: info?["CFBundleIdentifier"] as? String,
                displayName: info?["CFBundleDisplayName"] as? String,
                bundleName: info?["CFBundleName"] as? String,
            )
            if matches { return url }
        }
    }
    return nil
}

extension MacWindow {
    @MainActor fileprivate var isFocusAppCandidate: Bool { lifeStatus == .alive && !(parent is MacosPopupWindowsContainer) }

    @MainActor fileprivate var focusAppWindowCandidate: FocusAppWindowCandidate {
        let isMinimized = parent is MacosMinimizedWindowsContainer
        return FocusAppWindowCandidate(
            windowId: windowId,
            isWorkspaceBound: !isMinimized && !(parent is MacosHiddenAppsWindowsContainer) && toLiveFocusOrNil() != nil,
            isMinimized: isMinimized,
            workspaceName: nodeWorkspace?.name,
        )
    }
}
