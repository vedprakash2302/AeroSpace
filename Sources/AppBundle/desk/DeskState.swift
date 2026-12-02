import AppKit
import Common

/// A "desk" is a particular set of connected displays (e.g. "laptop only", "office: laptop + Dell + LG").
/// Desk memory remembers how workspaces and floating windows were arranged on each desk, and restores the arrangement
/// when the same set of displays is connected again
struct DeskState: Codable, Equatable, Sendable {
    /// Display id -> state of the monitor
    var monitors: [String: DeskMonitorState] = [:]
    /// ``DeskWindowKey`` -> floating window position
    var floatingWindows: [String: DeskFloatingWindow] = [:]
    /// Workspace name -> its tiling tree. nil in memory saved before tiling trees were remembered
    var tilingLayouts: [String: DeskTilingNode]? = nil
}

struct DeskMonitorState: Codable, Equatable, Sendable {
    var workspaces: [String]
    var visibleWorkspace: String
    /// Only for showing the desk in the Settings window
    var name: String? = nil
}

struct DeskFloatingWindow: Codable, Equatable, Sendable {
    var monitor: String
    var workspace: String
    var rect: RelativeRect
}

/// Rect relative to a monitor's visible rect, so that it can be mapped back even if the resolution changes
struct RelativeRect: Codable, Equatable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    init(_ rect: Rect, in container: Rect) {
        x = (rect.topLeftX - container.topLeftX) / container.width
        y = (rect.topLeftY - container.topLeftY) / container.height
        width = rect.width / container.width
        height = rect.height / container.height
    }

    func toAbsolute(in container: Rect) -> Rect {
        Rect(
            topLeftX: container.topLeftX + x * container.width,
            topLeftY: container.topLeftY + y * container.height,
            width: width * container.width,
            height: height * container.height,
        )
    }
}

func deskKey(displayIds: [String]) -> String { displayIds.sorted().joined(separator: ",") }

/// Native window ids are stable while the app is running, unlike AeroSpace window ids, which change when AeroSpace restarts
func deskWindowKey(appBundleId: String?, pid: Int32, nativeWindowId: UInt32) -> String {
    "\(appBundleId ?? "pid:\(pid)")|\(nativeWindowId)"
}

struct DeskRestorePlan: Equatable {
    struct Binding: Equatable {
        let workspace: String
        let monitor: String
    }

    var bindings: [Binding] = []
    /// Monitor id -> workspace to show
    var visibleWorkspaces: [String: String] = [:]
}

/// - Parameters:
///   - saved: what the desk looked like last time
///   - current: what it looks like now (only `monitors` is used)
///   - focusedWorkspace: never gets hidden, so that the user stays on what they were using
///   - isValidAssignment: `workspace-to-monitor-force-assignment` check. Config wins over memory
func planDeskRestore(
    saved: DeskState,
    current: DeskState,
    focusedWorkspace: String,
    isValidAssignment: (_ workspace: String, _ monitor: String) -> Bool,
) -> DeskRestorePlan {
    var plan = DeskRestorePlan()
    var location: [String: String] = [:] // workspace -> monitor
    for (monitor, state) in current.monitors {
        for workspace in state.workspaces {
            location[workspace] = monitor
        }
    }
    let existingWorkspaces = Set(location.keys)
    let restorableMonitors = saved.monitors.filter { current.monitors.keys.contains($0.key) }.sorted { $0.key < $1.key }

    for (monitor, savedMonitor) in restorableMonitors {
        for workspace in savedMonitor.workspaces
            where existingWorkspaces.contains(workspace) && location[workspace] != monitor && isValidAssignment(workspace, monitor)
        {
            plan.bindings.append(.init(workspace: workspace, monitor: monitor))
            location[workspace] = monitor
        }
    }

    let focusedMonitor = location[focusedWorkspace]
    for (monitor, savedMonitor) in restorableMonitors {
        let target = monitor == focusedMonitor ? focusedWorkspace : savedMonitor.visibleWorkspace
        if location[target] == monitor && current.monitors[monitor]?.visibleWorkspace != target {
            plan.visibleWorkspaces[monitor] = target
        }
    }
    // The focused workspace may have been moved to a monitor that isn't part of the saved desk
    if let focusedMonitor, plan.visibleWorkspaces[focusedMonitor] == nil,
       current.monitors[focusedMonitor]?.visibleWorkspace != focusedWorkspace
    {
        plan.visibleWorkspaces[focusedMonitor] = focusedWorkspace
    }
    return plan
}

/// Keeps the remembered floating windows that weren't observed this time (e.g. because their workspace hasn't been
/// visible since AeroSpace started), as long as the window is still alive
func mergeDeskFloatingWindows(
    observed: [String: DeskFloatingWindow],
    previous: [String: DeskFloatingWindow],
    aliveUnobservedKeys: Set<String>,
) -> [String: DeskFloatingWindow] {
    var result = observed
    for key in aliveUnobservedKeys where result[key] == nil {
        result[key] = previous[key]
    }
    return result
}

/// Moves a rect inside `container` (shrinking it if needed) if its center is outside of the container
func clampedIntoContainerIfOffscreen(_ rect: Rect, _ container: Rect) -> Rect? {
    let isOversized = rect.width > container.width || rect.height > container.height
    if container.contains(rect.center) && !isOversized { return nil }
    let width = min(rect.width, container.width)
    let height = min(rect.height, container.height)
    return Rect(
        topLeftX: rect.topLeftX.coerce(in: container.minX ... container.maxX - width),
        topLeftY: rect.topLeftY.coerce(in: container.minY ... container.maxY - height),
        width: width,
        height: height,
    )
}
