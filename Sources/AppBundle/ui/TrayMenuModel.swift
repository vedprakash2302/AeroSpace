import AppKit
import Common

public final class TrayMenuModel: ObservableObject {
    @MainActor public static let shared = TrayMenuModel()

    private init() {}

    /// Use the real renderer with a representative set even if the user only has one workspace.
    @MainActor static let styleExamples: TrayMenuModel = {
        let tray = TrayMenuModel()
        let workspaces = (1 ... 5).map {
            WorkspaceViewModel(name: String($0), suffix: "", isFocused: $0 == 2, isEffectivelyEmpty: false,
                               isVisible: $0 == 2, hasFullscreenWindows: false)
        }
        tray.update(trayText: "2", trayItems: [TrayItem(type: .workspace, name: "2", isActive: true, hasFullscreenWindows: false)], workspaces: workspaces)
        return tray
    }()

    // Not @Published: update(trayText:trayItems:workspaces:keptOpenPopups:keptLiveWindows:) tells about the changes in them at once
    private(set) var trayText: String = ""
    private(set) var trayItems: [TrayItem] = []
    private(set) var workspaces: [WorkspaceViewModel] = []
    private(set) var keptOpenPopups: [KeptOpenPopupViewModel] = []
    private(set) var keptLiveWindows: [KeptLiveWindowViewModel] = []
    /// Is "layouting" enabled
    @Published var isEnabled: Bool = true
    @Published var experimentalUISettings: ExperimentalUISettings = ExperimentalUISettings()
    @Published var sponsorshipMessage: String = sponsorshipPrompts.randomElement().orDie()
    @Published var lastReloadConfigContainedWarnings: Bool = false
    @Published var axPermissionStatus: AxPermissionStatus = .waitingWithPrompt

    /// Every change notification redraws the menu bar icon, even if nothing changed. So it's sent only if something
    /// changed, and once for all of the changes
    @MainActor func update(
        trayText: String,
        trayItems: [TrayItem],
        workspaces: [WorkspaceViewModel],
        keptOpenPopups: [KeptOpenPopupViewModel] = [],
        keptLiveWindows: [KeptLiveWindowViewModel] = [],
    ) {
        if self.trayText == trayText && self.trayItems == trayItems && self.workspaces == workspaces &&
            self.keptOpenPopups == keptOpenPopups && self.keptLiveWindows == keptLiveWindows
        {
            return
        }
        objectWillChange.send()
        self.trayText = trayText
        self.trayItems = trayItems
        self.workspaces = workspaces
        self.keptOpenPopups = keptOpenPopups
        self.keptLiveWindows = keptLiveWindows
    }
}

enum AxPermissionStatus: Equatable {
    case granted
    case waiting
    case waitingWithPrompt
}

@MainActor func updateTrayText() {
    let sortedMonitors = globalSortedMonitorInfos
    let focus = globalFocus
    let trayText = (activeMode?.takeIf { $0 != mainModeId }?.first.map { "(\($0.uppercased())) " } ?? "") +
        sortedMonitors
        .lazy
        .map {
            let hasFullscreenWindows = $0.visibleWorkspace.allLeafWindowsRecursive.contains { $0.isFullscreen }
            let visibleWorkspaceName = hasFullscreenWindows ? "[\($0.visibleWorkspace.name)]" : $0.visibleWorkspace.name
            return ($0.visibleWorkspace == focus.workspace && sortedMonitors.count > 1 ? "*" : "") + visibleWorkspaceName
        }
        .joined(separator: " │ ")
    let workspaces = Workspace.all.map {
        let apps = $0.windowsForUser.map { $0.app.name?.takeIf { !$0.isEmpty } }.filterNotNil().toSet()
        let dash = " - "
        let suffix = switch true {
            case !apps.isEmpty: dash + apps.sorted().joinTruncating(separator: ", ", length: 25)
            case $0.isVisible: dash + $0.workspaceMonitorInfo.name
            default: ""
        }
        let hasFullscreenWindows = $0.allLeafWindowsRecursive.contains { $0.isFullscreen }
        return WorkspaceViewModel(
            name: $0.name,
            suffix: suffix,
            isFocused: focus.workspace == $0,
            isEffectivelyEmpty: $0.isEmptyForUser,
            isVisible: $0.isVisible,
            hasFullscreenWindows: hasFullscreenWindows,
        )
    }
    var items = sortedMonitors.map {
        let hasFullscreenWindows = $0.visibleWorkspace.allLeafWindowsRecursive.contains { $0.isFullscreen }
        return TrayItem(
            type: .workspace,
            name: $0.visibleWorkspace.name,
            isActive: $0.visibleWorkspace == focus.workspace,
            hasFullscreenWindows: hasFullscreenWindows,
        )
    }
    let mode = activeMode?.takeIf { $0 != mainModeId }?.first.map {
        TrayItem(type: .mode, name: $0.uppercased(), isActive: true, hasFullscreenWindows: false)
    }
    if let mode {
        items.insert(mode, at: 0)
    }
    var keptByPid: [pid_t: KeptOpenPopupViewModel] = [:]
    var keptLiveWindows: [KeptLiveWindowViewModel] = []
    for window in Workspace.all.flatMap(\.allLeafWindowsRecursive) {
        if window.isPresentForPopupKeepOpen && window.isActiveTiledPopup {
            let pid = window.app.pid
            if keptByPid[pid] == nil {
                keptByPid[pid] = KeptOpenPopupViewModel(
                    pid: pid,
                    appName: window.app.displayName,
                    workspaceName: window.nodeWorkspace?.name,
                )
            }
        }
        if window.isKeptLive {
            keptLiveWindows.append(
                KeptLiveWindowViewModel(
                    windowId: window.windowId,
                    appName: window.app.displayName,
                    workspaceName: window.nodeWorkspace?.name,
                    isAutoDetected: window.isAutoDetectedShared,
                    isManual: window.isManuallyKeptLive,
                ),
            )
        }
    }
    let keptOpenPopups = keptByPid.values.sorted { ($0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending) || ($0.appName == $1.appName && $0.pid < $1.pid) }
    keptLiveWindows.sort { lhs, rhs in
        let cmp = lhs.appName.localizedCaseInsensitiveCompare(rhs.appName)
        return cmp == .orderedAscending || (cmp == .orderedSame && lhs.windowId.rawId < rhs.windowId.rawId)
    }
    TrayMenuModel.shared.update(
        trayText: trayText,
        trayItems: items,
        workspaces: workspaces,
        keptOpenPopups: keptOpenPopups,
        keptLiveWindows: keptLiveWindows,
    )
}

struct KeptLiveWindowViewModel: Hashable, Identifiable {
    let windowId: OpaqueWindowId
    let appName: String
    let workspaceName: String?
    let isAutoDetected: Bool
    let isManual: Bool

    var id: OpaqueWindowId { windowId }
}

struct KeptOpenPopupViewModel: Hashable, Identifiable {
    let pid: pid_t
    let appName: String
    let workspaceName: String?

    var id: pid_t { pid }
}

struct WorkspaceViewModel: Hashable {
    let name: String
    let suffix: String
    let isFocused: Bool
    let isEffectivelyEmpty: Bool
    let isVisible: Bool
    let hasFullscreenWindows: Bool
}

enum TrayItemType: String, Hashable {
    case mode
    case workspace
}

private let validLetters = "A" ... "Z"

struct TrayItem: Hashable, Identifiable {
    let type: TrayItemType
    let name: String
    let isActive: Bool
    let hasFullscreenWindows: Bool
    var systemImageName: String? {
        // System image type is only valid for numbers 0 to 50 and single capital char workspace name
        switch Int(name) {
            case let number?: if !(0 ... 50).contains(number) { return nil }
            case nil where name.count == 1: if !validLetters.contains(name) { return nil }
            default: return nil
        }
        let lowercasedName = name.lowercased()
        return switch type {
            case .mode: "\(lowercasedName).circle"
            case .workspace where isActive: "\(lowercasedName).square.fill"
            case .workspace: "\(lowercasedName).square"
        }
    }
    var id: String {
        return type.rawValue + name
    }
}
