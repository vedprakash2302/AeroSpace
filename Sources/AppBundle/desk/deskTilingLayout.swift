import AppKit
import Common

/// A workspace's tiling tree on a desk: containers with their layout and orientation, and windows. Each node keeps its
/// part of its container rather than its size, so that it fits a display of another size
struct DeskTilingNode: Codable, Equatable, Sendable {
    /// A window. See: ``deskWindowKey``
    var window: String? = nil
    /// A container: `tiles` or `accordion`
    var layout: String? = nil
    /// A container: `h` or `v`
    var orientation: String? = nil
    /// The part of the parent container, from 0 to 1
    var share: Double
    var children: [DeskTilingNode]? = nil

    fileprivate var layoutValue: Layout? { layout.flatMap(Layout.init(rawValue:)) }

    fileprivate var orientationValue: Orientation? {
        switch orientation {
            case "h": .h
            case "v": .v
            default: nil
        }
    }

    /// The same tree, with parts that differ only by rounding
    func matches(_ other: DeskTilingNode) -> Bool {
        let children = children ?? []
        let otherChildren = other.children ?? []
        return window == other.window && layout == other.layout && orientation == other.orientation &&
            abs(share - other.share) < 0.01 && children.count == otherChildren.count &&
            zip(children, otherChildren).allSatisfy { $0.matches($1) }
    }

    fileprivate func containsAny(of windows: [String: Window]) -> Bool {
        if let window { return windows[window] != nil }
        return (children ?? []).contains { $0.containsAny(of: windows) }
    }
}

/// A window out of the tiling tree for now (its app is hidden, or it's minimized or in native fullscreen), with the
/// spot it returns to
typealias AwayWindow = (window: Window, slot: PrevTilingSlot)

@MainActor func windowsAwayFromTiling() -> [AwayWindow] {
    let windows: [Window] = isUnitTest ? Workspace.all.flatMap(\.allLeafWindowsRecursive) : MacWindow.allWindows
    return windows.compactMap { window in window.prevTilingSlot.map { (window, $0) } }
}

/// nil if the workspace has no tiled windows. Windows that are away count at the spot they return to
@MainActor
func deskTilingLayout(of workspace: Workspace, key: (Window) -> String?, away: [AwayWindow]) -> DeskTilingNode? {
    snapshot(workspace.rootTilingContainer, share: 1, key, away)
}

@MainActor
private func snapshot(_ container: TilingContainer, share: Double, _ key: (Window) -> String?, _ away: [AwayWindow]) -> DeskTilingNode? {
    let weights = container.children.map { Double($0.getWeight(container.orientation)) }
    let total = weights.reduce(0, +)
    var children: [DeskTilingNode] = []
    for (child, weight) in zip(container.children, weights) {
        let share = total > 0 ? weight / total : 1 / Double(weights.count)
        if let window = child as? Window, let key = key(window) {
            children.append(DeskTilingNode(window: key, share: share))
        } else if let child = child as? TilingContainer, let node = snapshot(child, share: share, key, away) {
            children.append(node)
        }
    }
    for (window, slot) in away.filter({ $0.slot.parent === container }).sorted(by: { $0.slot.index < $1.slot.index }) {
        guard let key = key(window) else { continue }
        let share = min(max(Double(slot.share), 0.05), 0.95)
        for index in children.indices {
            children[index].share *= 1 - share
        }
        children.insert(DeskTilingNode(window: key, share: share), at: min(slot.index, children.count))
    }
    if children.isEmpty { return nil }
    for index in children.indices {
        children[index].share = (children[index].share * 1000).rounded() / 1000 // Stable in the file
    }
    return DeskTilingNode(
        layout: container.layout.rawValue,
        orientation: container.orientation == .h ? "h" : "v",
        share: share,
        children: children,
    )
}

/// Rebuilds the workspace's tiling tree the way it was on this desk. Windows that aren't on the workspace any more are
/// skipped, and windows opened since get a tile at the end. Windows that are away get their spot in the rebuilt tree
@MainActor
func restoreTilingLayout(_ saved: DeskTilingNode, on workspace: Workspace, key: (Window) -> String?, away: [AwayWindow]) {
    let root = workspace.rootTilingContainer
    guard root.lifeStatus == .alive, let layout = saved.layoutValue, let orientation = saved.orientationValue,
          deskTilingLayout(of: workspace, key: key, away: away)?.matches(saved) != true else { return }
    let tiled = root.allLeafWindowsRecursive
    let awayHere = away.filter { $0.slot.parent?.nodeWorkspace === workspace }
    var windows: [String: Window] = [:]
    for window in tiled + awayHere.map(\.window) {
        if let key = key(window), windows[key] == nil { windows[key] = window }
    }
    let mostRecent = workspace.mostRecentWindowRecursive
    let awayParents = awayHere.map { ($0.window, $0.window.parent) }

    for window in tiled {
        window.unbindFromParent()
    }
    for child in root.children {
        child.unbindFromParent()
    }
    root.layout = layout
    root.changeOrientation(orientation)
    build(saved, into: root, width: workspace.getWeight(.h), height: workspace.getWeight(.v), &windows)
    for window in tiled where window.parent == nil {
        window.bind(to: root, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
    }
    // An away window was put into the tree only to learn its spot. It goes back to where it was
    for (window, parent) in awayParents {
        guard window.parent is TilingContainer, let parent else { continue }
        let slot = PrevTilingSlot(window)
        window.bind(to: parent, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        window.prevTilingSlot = slot
    }
    mostRecent?.markAsMostRecentChild()
}

@MainActor
private func build(_ node: DeskTilingNode, into container: TilingContainer, width: CGFloat, height: CGFloat, _ windows: inout [String: Window]) {
    let present = (node.children ?? []).filter { $0.containsAny(of: windows) }
    let total = present.sumOfDouble(\.share)
    for child in present {
        let share = total > 0 ? CGFloat(child.share / total) : 1 / CGFloat(present.count)
        // Weights are sizes: together they fill the container
        let weight = share * (container.orientation == .h ? width : height)
        if let key = child.window {
            windows.removeValue(forKey: key)?.bind(to: container, adaptiveWeight: weight, index: INDEX_BIND_LAST)
        } else if let layout = child.layoutValue, let orientation = child.orientationValue {
            let nested = TilingContainer(parent: container, adaptiveWeight: weight, orientation, layout, index: INDEX_BIND_LAST)
            build(
                child,
                into: nested,
                width: container.orientation == .h ? weight : width,
                height: container.orientation == .v ? weight : height,
                &windows,
            )
        }
    }
}
