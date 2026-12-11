import AppKit
import Common

/// Docking, undocking and waking up from sleep reconfigure displays in several steps.
/// Wait for the set of displays to stay unchanged for this long before restoring a desk
private let deskSettleDelay: Duration = .milliseconds(1500)
private let deskMemorySaveDelay: Duration = .seconds(2)

@MainActor private var _deskMemory: [String: DeskState]? = nil
/// The desk whose memory is being recorded. nil until the first desk is restored
@MainActor private var currentDeskKey: String? = nil
@MainActor private var lastDisplayChange: ContinuousClock.Instant? = nil
@MainActor private var saveDeskMemoryJob: Task<(), any Error>? = nil
/// The displays changed since the desk was last restored, or woke up. macOS may have moved windows meanwhile, also when the
/// same displays come back, e.g. once the lid is closed and opened again. Not when only the visible area changed, e.g. the
/// menu bar was set to hide
@MainActor private var displaysChangedSinceRestore = false
/// The displays and their frames when the desk was last restored
@MainActor private var restoredDisplays: String? = nil

@MainActor private func displaysSignature(_ monitors: [MonitorInfo]) -> String {
    monitors.map { "\($0.displayId) \($0.rect.logDescription)" }.sorted().joined(separator: ", ")
}

/// macOS may move windows while the displays wake up, without telling that the displays changed
@MainActor func onDisplaysWoke() {
    displaysChangedSinceRestore = true
    scheduleRefreshOnceDisplaysSettle()
}

/// Displays may have changed or woken while the screen was locked, when AX isn't usable. Restore once unlocked
@MainActor func onScreenUnlocked() {
    eventLog("The screen was unlocked")
    guard displaysChangedSinceRestore || currentDeskKey == nil else { return }
    if isDisplayConfigurationSettled {
        scheduleCancellableCompleteRefreshSession(.globalObserver("screenIsUnlocked"))
        if isScreenLocked() {
            Task.startUnstructured { @MainActor in
                try await Task.sleep(for: .milliseconds(300))
                if TrayMenuModel.shared.isEnabled && (displaysChangedSinceRestore || currentDeskKey == nil) &&
                    isDisplayConfigurationSettled && !isScreenLocked()
                {
                    scheduleCancellableCompleteRefreshSession(.globalObserver("screenIsUnlocked"))
                }
            }
        }
    }
}

private var deskMemoryFileUrl: URL {
    appStateDir.appending(path: "desk-memory.json")
}

@MainActor private var deskMemory: [String: DeskState] {
    get {
        if let _deskMemory { return _deskMemory }
        let loaded = (try? Data(contentsOf: deskMemoryFileUrl))
            .flatMap { try? JSONDecoder().decode([String: DeskState].self, from: $0) } ?? [:]
        _deskMemory = loaded
        return loaded
    }
    set {
        _deskMemory = newValue
        saveDeskMemoryJob?.cancel()
        saveDeskMemoryJob = Task.startUnstructured { @MainActor in
            try await Task.sleep(for: deskMemorySaveDelay)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(newValue)
            try FileManager.default.createDirectory(at: deskMemoryFileUrl.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: deskMemoryFileUrl, options: .atomic)
        }
    }
}

@MainActor func onDisplayConfigurationChanged() {
    if displaysSignature(globalUnsortedMonitorInfos) != restoredDisplays { displaysChangedSinceRestore = true }
    eventLog("Displays changed: \(monitorsLogDescription)")
    scheduleRefreshOnceDisplaysSettle()
}

@MainActor private func scheduleRefreshOnceDisplaysSettle() {
    lastDisplayChange = .now
    Task.startUnstructured { @MainActor in
        try await Task.sleep(for: deskSettleDelay)
        if isDisplayConfigurationSettled {
            scheduleCancellableCompleteRefreshSession(.globalObserver("didChangeScreenParameters"))
        }
    }
}

/// Displays were connected, disconnected or rearranged in the last few seconds
@MainActor var displaysChangedRecently: Bool {
    lastDisplayChange.map { $0.duration(to: .now) < .seconds(5) } ?? false
}

@MainActor private var isDisplayConfigurationSettled: Bool {
    lastDisplayChange.map { $0.duration(to: .now) >= deskSettleDelay } ?? true
}

@MainActor private func computeDeskKey(_ monitors: [MonitorInfo]) -> String {
    deskKey(displayIds: monitors.map(\.displayId))
}

struct RememberedDesk {
    let key: String
    let monitorNames: [String]
    let floatingWindowCount: Int
    let isCurrent: Bool
}

@MainActor func rememberedDesks() -> [RememberedDesk] {
    deskMemory.map { key, state in
        RememberedDesk(
            key: key,
            monitorNames: state.monitors.values.map { $0.name ?? "Unknown monitor" }.sorted(),
            floatingWindowCount: state.floatingWindows.count,
            isCurrent: key == currentDeskKey,
        )
    }.sorted { ($0.isCurrent ? 0 : 1, $0.monitorNames.joined()) < ($1.isCurrent ? 0 : 1, $1.monitorNames.joined()) }
}

/// The current desk starts to be recorded again on the next refresh
@MainActor func forgetDesk(_ key: String) {
    deskMemory[key] = nil
}

/// Restores the remembered arrangement once the set of connected displays changes (and on startup)
@MainActor func restoreDeskIfDisplaysChanged() async throws {
    if isUnitTest || isScreenLocked() { return }
    let monitors = globalUnsortedMonitorInfos
    let key = computeDeskKey(monitors)
    if !isDisplayConfigurationSettled { return }
    let isSameDesk = key == currentDeskKey
    if isSameDesk && !displaysChangedSinceRestore { return }
    displaysChangedSinceRestore = false
    restoredDisplays = displaysSignature(monitors)
    forgetRequestedFramesOfAllWindows()
    if isSameDesk {
        // The same displays came back. Floating windows go back to where they were, the layout puts the tiled ones back
        eventLog("Displays came back the same: \(monitorsLogDescription). Putting the floating windows back")
        let restored = deskMemory[key].map { restoreFloatingWindows($0.floatingWindows) } ?? []
        try await bringOffscreenFloatingWindowsBack(except: restored)
        return
    }
    eventLog("Restoring the desk of \(monitorsLogDescription)\(deskMemory[key] == nil ? ", not seen before" : "")")
    currentDeskKey = key

    let monitorsById = Dictionary(monitors.map { ($0.displayId, $0) }, uniquingKeysWith: { first, _ in first })
    var restoredFloatingWindows: Set<String> = []
    if let saved = deskMemory[key] {
        let plan = planDeskRestore(
            saved: saved,
            current: DeskState(monitors: currentDeskMonitorStates(monitors)),
            focusedWorkspace: globalFocus.workspace.name,
            isValidAssignment: { workspace, monitor in
                guard let forced = Workspace.get(byName: workspace).forceAssignedMonitorInfo else { return true }
                return forced.displayId == monitor
            },
        )
        for binding in plan.bindings {
            _ = monitorsById[binding.monitor]?.bindWorkspace(Workspace.get(byName: binding.workspace))
        }
        for (monitor, workspace) in plan.visibleWorkspaces {
            _ = monitorsById[monitor]?.setVisibleWorkspace(Workspace.get(byName: workspace))
        }
        restoredFloatingWindows = restoreFloatingWindows(saved.floatingWindows)
        let away = windowsAwayFromTiling()
        for workspace in Workspace.all {
            guard let layout = saved.tilingLayouts?[workspace.name] else { continue }
            restoreTilingLayout(layout, on: workspace, key: windowDeskKey, away: away)
        }
    }
    try await bringOffscreenFloatingWindowsBack(except: restoredFloatingWindows)
}

/// Records the arrangement of the current desk. Must be called after the layout, so that floating window frames are fresh
@MainActor func recordDeskState() {
    if isUnitTest || isScreenLocked() { return }
    // Windows that macOS may have moved aren't recorded before they're put back
    guard let currentDeskKey, isDisplayConfigurationSettled, !displaysChangedSinceRestore else { return }
    let monitors = globalUnsortedMonitorInfos
    guard computeDeskKey(monitors) == currentDeskKey else { return } // Displays changed, but not yet restored

    var observed: [String: DeskFloatingWindow] = [:]
    var aliveUnobserved: Set<String> = []
    for workspace in Workspace.all {
        let monitor = workspace.workspaceMonitorInfo
        for window in workspace.floatingWindows {
            guard let window = window as? MacWindow, let key = window.deskWindowKey else { continue }
            let rect = window.isHiddenInCorner
                ? window.floatingFrameAfterUnhide(monitorRect: monitor.rect)
                : window.lastObservedFloatingRect
            if let rect {
                observed[key] = DeskFloatingWindow(
                    monitor: monitor.displayId,
                    workspace: workspace.name,
                    rect: RelativeRect(rect, in: monitor.visibleRect),
                )
            } else {
                aliveUnobserved.insert(key)
            }
        }
    }
    let previous = deskMemory[currentDeskKey]
    let away = windowsAwayFromTiling()
    var tilingLayouts: [String: DeskTilingNode] = [:]
    for workspace in Workspace.all {
        tilingLayouts[workspace.name] = deskTilingLayout(of: workspace, key: windowDeskKey, away: away)
    }
    let state = DeskState(
        monitors: currentDeskMonitorStates(monitors),
        floatingWindows: mergeDeskFloatingWindows(
            observed: observed,
            previous: previous?.floatingWindows ?? [:],
            aliveUnobservedKeys: aliveUnobserved,
        ),
        tilingLayouts: tilingLayouts,
    )
    if previous != state {
        deskMemory[currentDeskKey] = state
    }
}

@MainActor private func currentDeskMonitorStates(_ monitors: [MonitorInfo]) -> [String: DeskMonitorState] {
    var result: [String: DeskMonitorState] = [:]
    for info in monitors {
        let monitor = info.toMonitorOrRearrangeMonitors()
        result[info.displayId] = DeskMonitorState(
            workspaces: monitor.getWorkspacesContainerOrCreate().children.filterIsInstance(of: Workspace.self).map(\.name),
            visibleWorkspace: info.visibleWorkspace.name,
            name: info.name,
        )
    }
    return result
}

/// Returns keys of the restored windows
@MainActor private func restoreFloatingWindows(_ saved: [String: DeskFloatingWindow]) -> Set<String> {
    var restored: Set<String> = []
    for workspace in Workspace.all {
        let monitor = workspace.workspaceMonitorInfo
        for window in workspace.floatingWindows {
            guard let window = window as? MacWindow, let key = window.deskWindowKey, let savedWindow = saved[key],
                  savedWindow.workspace == workspace.name || window.isSticky,
                  savedWindow.monitor == monitor.displayId else { continue }
            let rect = savedWindow.rect.toAbsolute(in: monitor.visibleRect)
            eventLog("  \(window.logDescription) on workspace \(workspace.name) back to \(rect.logDescription)")
            window.restoreFloatingFrame(rect, monitorRect: monitor.rect)
            restored.insert(key)
        }
    }
    return restored
}

/// After a display is disconnected, floating windows may end up off-screen or larger than the remaining screen
@MainActor private func bringOffscreenFloatingWindowsBack(except skip: Set<String>) async throws {
    let windows = Workspace.all.filter { $0.isVisible }
        .flatMap(\.floatingWindows)
        .filterIsInstance(of: MacWindow.self)
        .filter { !$0.isHiddenInCorner && !skip.contains($0.deskWindowKey ?? "") }
    let cm = CancellationMode.cancellable
    let rects = try await windows.mapConcurrentlyOnMain(cm) { try await $0.getAxRect(cm) }
    for (window, rect) in zip(windows, rects) {
        guard let rect, let workspace = window.nodeWorkspace else { continue }
        if let clamped = clampedIntoContainerIfOffscreen(rect, workspace.workspaceMonitorInfo.visibleRect) {
            eventLog("  \(window.logDescription) was off the screen at \(rect.logDescription), moved to \(clamped.logDescription)")
            window.setAxFrame(clamped.topLeftCorner, clamped.size)
            window.lastObservedFloatingRect = clamped
        }
    }
}

/// macOS may have moved windows while the displays changed, without AeroSpace noticing. Their frames are set again, also
/// the ones that AeroSpace asked for last
@MainActor private func forgetRequestedFramesOfAllWindows() {
    for window in MacWindow.allWindows {
        window.macApp.forgetRequestedFrame(window.windowId)
    }
}

extension MacWindow {
    @MainActor var deskWindowKey: String? {
        macApp.nativeWindowId(of: windowId).map {
            AppBundle.deskWindowKey(appBundleId: macApp.rawAppBundleId, pid: macApp.pid, nativeWindowId: $0)
        }
    }
}

@MainActor private func windowDeskKey(_ window: Window) -> String? { (window as? MacWindow)?.deskWindowKey }
