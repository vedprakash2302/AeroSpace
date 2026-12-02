import AppKit
import Common

/// Fork: an app's window that opens again takes the tile of the app's window that closed last. E.g. an app restarts to
/// update. Its new window would come at the end of the workspace otherwise, and the windows would swap sides
struct ClosedTile {
    let slot: PrevTilingSlot
    let workspace: String
}

/// By app bundle id
@MainActor var closedTiles: [String: ClosedTile] = [:]

/// Called when a window is closed, before it leaves the tree. Only the app's last tiled window counts: while the app has
/// another one, a new window is an extra one (see handleExtraWindow)
@MainActor func rememberTileOfClosedWindow(_ window: Window) {
    guard let appId = window.app.rawAppBundleId, window.parent is TilingContainer, let workspace = window.nodeWorkspace,
          !hasOtherTiledWindows(window), let slot = PrevTilingSlot(window) else { return }
    closedTiles[appId] = ClosedTile(slot: slot, workspace: workspace.name)
}

/// Called once the on-window-detected callbacks put the new window where it goes. It stays on that workspace
@MainActor func returnToTileOfClosedWindow(_ window: Window) {
    guard let appId = window.app.rawAppBundleId, let closed = closedTiles[appId], window.parent is TilingContainer,
          let workspace = window.nodeWorkspace, workspace.name == closed.workspace, !hasOtherTiledWindows(window)
    else { return }
    closedTiles.removeValue(forKey: appId)
    let binding = window.unbindFromParent()
    if !window.bindToPrevTilingSlot(closed.slot, workspace: workspace) {
        window.bind(to: binding.parent, adaptiveWeight: binding.adaptiveWeight, index: binding.index)
    }
}

/// Windows away from the tiling for now (e.g. of a hidden app) count: they come back to their tile
@MainActor private func hasOtherTiledWindows(_ window: Window) -> Bool {
    otherWindowsOfApp(window).contains { $0.parent is TilingContainer || $0.prevTilingSlot != nil }
}
