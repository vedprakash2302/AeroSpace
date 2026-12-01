import AppKit
import Common

@MainActor func normalizeLayoutReason() async throws {
    for workspace in Workspace.all {
        let windows: [Window] = workspace.allLeafWindowsRecursive
        try await _normalizeLayoutReason(workspace: workspace, windows: windows)
    }
    try await _normalizeLayoutReason(workspace: globalFocus.workspace, windows: macosMinimizedWindowsContainer.children.filterIsInstance(of: Window.self))
    try await validateStillPopups()
}

@MainActor private func validateStillPopups() async throws {
    for node in macosPopupWindowsContainer.children {
        let popup = (node as! MacWindow)
        let windowLevel = try await popup.getWindowLevel(.cancellable)
        if try await popup.isWindowHeuristic(windowLevel, .cancellable) {
            try await popup.relayoutWindow(on: globalFocus.workspace, .cancellable)
            await runOnWindowDetected(ifConventional: popup)
        }
    }
}

@MainActor private func _normalizeLayoutReason(workspace: Workspace, windows: [Window]) async throws {
    let cm = CancellationMode.cancellable
    let states = try await windows.mapConcurrentlyOnMain(cm) { try await $0.getMacosWindowNativeState(cm) }
    for (window, state) in zip(windows, states) {
        let isMacosFullscreen = state == .nativeFullscreen
        let isMacosMinimized = state == .nativeMinimized
        let isMacosWindowOfHiddenApp = !isMacosFullscreen && !isMacosMinimized &&
            !config.automaticallyUnhideMacosHiddenApps && window.macAppUnsafe.nsApp.isHidden
        switch window.layoutReason {
            case .standard:
                guard window.windowParentCases != nil else { continue }
                switch true {
                    case isMacosFullscreen:
                        enterMacOsNativeUnconventionalState(window: window, container: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER)
                    case isMacosMinimized:
                        enterMacOsNativeUnconventionalState(window: window, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
                    case isMacosWindowOfHiddenApp:
                        enterMacOsNativeUnconventionalState(window: window, container: workspace.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER)
                    default: break
                }
            case .macos(let prevParentKind):
                if !isMacosFullscreen && !isMacosMinimized && !isMacosWindowOfHiddenApp {
                    try await exitMacOsNativeUnconventionalState(window: window, prevParentKind: prevParentKind, workspace: workspace, .cancellable)
                }
        }
    }
}

/// Moves the window out of its conventional parent into one of the macOS native state containers (hidden app,
/// minimized, native fullscreen), remembering where it was so that ``exitMacOsNativeUnconventionalState`` can put it back
@MainActor func enterMacOsNativeUnconventionalState(window: Window, container: NonLeafTreeNodeObject, adaptiveWeight: CGFloat) {
    guard let parent = window.windowParentCases else { return }
    switch parent.kind {
        case .tilingContainer, .floatingWindowsContainer, .macosPopupWindowsContainer:
            window.layoutReason = .macos(prevParentKind: parent.kind)
            window.prevTilingSlot = PrevTilingSlot(window)
        case .macosMinimizedWindowsContainer, .macosHiddenAppsWindowsContainer, .macosFullscreenWindowsContainer:
            // Already in an unconventional state (e.g. a hidden app's window got minimized). Keep the original reason
            if case .standard = window.layoutReason {
                window.layoutReason = .macos(prevParentKind: parent.kind)
            }
    }
    window.bind(to: container, adaptiveWeight: adaptiveWeight, index: INDEX_BIND_LAST)
}

@MainActor func exitMacOsNativeUnconventionalState(
    window: Window,
    prevParentKind: WindowParentCases.Kind,
    workspace: Workspace,
    _ cm: CancellationMode,
) async throws {
    window.layoutReason = .standard
    let prevTilingSlot = window.prevTilingSlot
    window.prevTilingSlot = nil
    switch prevParentKind {
        case .floatingWindowsContainer:
            window.bindAsFloatingWindow(to: workspace)
        case .tilingContainer:
            if let prevTilingSlot, window.bindToPrevTilingSlot(prevTilingSlot, workspace: workspace) {
                break
            }
            try await window.relayoutWindow(on: workspace, cm, forceTile: true)
        case .macosPopupWindowsContainer: // Since the window was minimized/fullscreened it was mistakenly detected as popup. Relayout the window
            try await window.relayoutWindow(on: workspace, cm)
        // The window was moved by macos-native-fullscreen/macos-native-minimize commands, which only record prevTilingSlot
        case .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer, .macosHiddenAppsWindowsContainer:
            if let prevTilingSlot, window.bindToPrevTilingSlot(prevTilingSlot, workspace: workspace) {
                break
            }
            try await window.relayoutWindow(on: workspace, cm)
    }
}

extension Window {
    /// Returns false if the slot can't be restored (e.g. its container and neighbor are gone, or moved to another workspace)
    @MainActor
    func bindToPrevTilingSlot(_ slot: PrevTilingSlot, workspace: Workspace) -> Bool {
        // 1. The original container is still there and still has the same shape
        if let parent = slot.parent, parent.nodeWorkspace == workspace, parent.lifeStatus != .deadOrInvisible,
           parent.orientation == slot.orientation, parent.layout == slot.layout
        {
            bind(to: parent, adaptiveWeight: slot.weight, index: min(slot.index, parent.children.count))
            return true
        }
        // 2. The original container got flattened when this window left it. Recreate the split around the neighbor
        guard let neighbor = slot.neighbor, neighbor !== self, neighbor.nodeWorkspace == workspace,
              let neighborParent = neighbor.parent as? TilingContainer,
              let neighborIndex = neighbor.ownIndex(in: .all) else { return false }
        if neighborParent.orientation == slot.orientation && neighborParent.layout == slot.layout {
            bind(to: neighborParent, adaptiveWeight: slot.weight, index: slot.isAfterNeighbor ? neighborIndex + 1 : neighborIndex)
        } else {
            let neighborBinding = neighbor.unbindFromParent()
            let container = TilingContainer(
                parent: neighborParent,
                adaptiveWeight: neighborBinding.adaptiveWeight,
                slot.orientation,
                slot.layout,
                index: neighborBinding.index,
            )
            neighbor.bind(to: container, adaptiveWeight: slot.neighborWeight, index: 0)
            bind(to: container, adaptiveWeight: slot.weight, index: slot.isAfterNeighbor ? INDEX_BIND_LAST : 0)
        }
        return true
    }
}
