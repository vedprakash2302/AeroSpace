import AppKit
import Common

public final class TrayMenuModel: ObservableObject {
    @MainActor public static let shared = TrayMenuModel()

    private init() {}

    // Not @Published: update(trayText:trayItems:workspaces:keptOpenPopups:) tells about the changes in them at once
    private(set) var trayText: String = ""
    private(set) var trayItems: [TrayItem] = []
    private(set) var workspaces: [WorkspaceViewModel] = []
    private(set) var keptOpenPopups: [KeptOpenPopupViewModel] = []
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
    ) {
        if self.trayText == trayText && self.trayItems == trayItems && self.workspaces == workspaces &&
            self.keptOpenPopups == keptOpenPopups
        {
            return
        }
        objectWillChange.send()
        self.trayText = trayText
        self.trayItems = trayItems
        self.workspaces = workspaces
        self.keptOpenPopups = keptOpenPopups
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
    for window in Workspace.all.flatMap(\.allLeafWindowsRecursive) where window.isPresentForPopupKeepOpen && window.isKeptOpenPopup {
        let pid = window.app.pid
        let existing = keptByPid[pid]
        let isPinned = window.isSticky || existing?.isPinned == true
        let workspaceName = isPinned ? nil : (existing?.workspaceName ?? window.nodeWorkspace?.name)
        keptByPid[pid] = KeptOpenPopupViewModel(
            pid: pid,
            appName: window.app.displayName,
            isPinned: isPinned,
            workspaceName: workspaceName,
        )
    }
    let keptOpenPopups = keptByPid.values.sorted { ($0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending) || ($0.appName == $1.appName && $0.pid < $1.pid) }
    TrayMenuModel.shared.update(trayText: trayText, trayItems: items, workspaces: workspaces, keptOpenPopups: keptOpenPopups)
}

struct KeptOpenPopupViewModel: Hashable, Identifiable {
    let pid: pid_t
    let appName: String
    let isPinned: Bool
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
