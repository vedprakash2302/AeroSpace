import AppKit
import Common

open class Window: TreeNode, Hashable {
    let windowId: OpaqueWindowId
    let app: any AbstractApp
    var lastFloatingSize: CGSize?
    /// Sticky windows are always floating and shown on every workspace of their monitor. See: StickyCommand
    var isSticky: Bool = false
    /// The last known frame of a floating window on a visible workspace. Used by desk memory
    var lastObservedFloatingRect: Rect?
    var isFullscreen: Bool = false
    var noOuterGapsInFullscreen: Bool = false
    /// See: FloatingFill
    var floatingFill: FloatingFill? = nil
    var layoutReason: LayoutReason = .standard
    /// Where the window was tiled before macOS hid, minimized or fullscreened it. See ``PrevTilingSlot``
    var prevTilingSlot: PrevTilingSlot? = nil
    /// The workspace that a minimized window was on: it comes back there, rather than to the focused workspace, so that it
    /// stays where the user and their rules put it. See: normalizeLayoutReason
    var workspaceBeforeMinimized: String? = nil
    var lifeStatus: WindowLifeStatus = .alive
    /// The smallest size the app lets the window have. macOS doesn't tell, so it's learned when the window stays bigger
    /// than its tiling slot. See: checkMinimumSizesAfterLayout
    var learnedMinimumSize: CGSize = .zero
    /// The window opened while its app already had a window. See: handleExtraWindow
    var extraWindow: ExtraWindowKind? = nil

    @MainActor
    init(id: OpaqueWindowId, _ app: any AbstractApp, lastFloatingSize: CGSize?, parent: NonLeafTreeNodeObject, adaptiveWeight: CGFloat, index: Int) {
        self.windowId = id
        self.app = app
        self.lastFloatingSize = lastFloatingSize
        super.init(parent: parent, adaptiveWeight: adaptiveWeight, index: index)
    }

    @MainActor static func get(byId windowId: OpaqueWindowId) -> Window? { // todo make non optional
        isUnitTest
            ? Workspace.all.flatMap { $0.allLeafWindowsRecursive }.first(where: { $0.windowId == windowId })
            : MacWindow.allWindowsMap[windowId]
    }

    @MainActor static func get(byNativeId nativeWindowId: UInt32, pid: pid_t) -> Window? {
        MacApp.allAppsMap[pid]?.opaqueWindowId(of: nativeWindowId).flatMap { get(byId: $0) }
    }

    @MainActor
    func closeAxWindow() { die("Not implemented") }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(windowId)
    }

    func getAxSize(_ cm: CancellationMode) async throws -> CGSize? { die("Not implemented") }
    func getTitle(_ cm: CancellationMode) async throws -> String { die("Not implemented") }

    func isMacosFullscreen(_ cm: CancellationMode) async throws -> Bool { false }
    func isMacosMinimized(_ cm: CancellationMode) async throws -> Bool { false }
    func getMacosWindowNativeState(_ cm: CancellationMode) async throws -> MacosWindowNativeState? {
        if try await isMacosFullscreen(cm) { return .nativeFullscreen }
        if try await isMacosMinimized(cm) { return .nativeMinimized }
        return .normal
    }

    var isHiddenInCorner: Bool { die("Not implemented") }
    @MainActor func nativeFocus() { die("Not implemented") }
    @MainActor func setNativeMinimized(_ value: Bool) { die("Not implemented") }
    func getAxRect(_ cm: CancellationMode) async throws -> Rect? { die("Not implemented") }
    func getCenter(_ cm: CancellationMode) async throws -> Point? { try await getAxRect(cm)?.center }
    /// Same as getAxRect, but without waiting for the app if possible. See: MacWindow.getQuickRect
    /// `toKeep`: the frame is kept, e.g. as the window's size or as where it was. See: windowServerRectsOfUnscaledWindows
    @MainActor func getQuickRect(_ cm: CancellationMode, toKeep: Bool = false) async throws -> Rect? { try await getAxRect(cm) }

    func setAxFrame(_ topLeft: Point?, _ size: CGSize?) { die("Not implemented") }
}

enum MacosWindowNativeState: Sendable {
    case normal
    case nativeMinimized
    case nativeFullscreen
}

enum LayoutReason: Equatable {
    case standard
    /// Reason for the cur temp layout is macOS native fullscreen, minimize, or hide
    case macos(prevParentKind: WindowParentCases.Kind)
}

/// Remembers the exact tiling position of a window that temporarily leaves the tiling tree (macOS hide, minimize or
/// native fullscreen), so that it can return to the same spot with the same size instead of being re-inserted next to
/// the most recent window
struct PrevTilingSlot {
    weak var parent: TilingContainer?
    let index: Int
    let weight: CGFloat
    /// The part of the container the window took, from 0 to 1. Weights are sizes in points, and the other windows grow
    /// while the window is away, so the weight alone would give it a smaller part each time it comes back
    let share: CGFloat
    let orientation: Orientation
    let layout: Layout
    /// Adjacent sibling. Used to recreate the split if `parent` got flattened after the window left
    weak var neighbor: TreeNode?
    let neighborWeight: CGFloat
    /// The part of the space of the window and its neighbor that the window took
    let shareWithNeighbor: CGFloat
    let isAfterNeighbor: Bool

    @MainActor init?(_ window: Window) {
        guard let parent = window.parent as? TilingContainer,
              let index = window.ownIndex(in: .all) else { return nil }
        self.parent = parent
        self.index = index
        let weight = window.getWeight(parent.orientation)
        self.weight = weight
        // The window counts even if it isn't inhabited any more, e.g. it's closed
        let total = weight + CGFloat(parent.inhabitedChildren.filter { $0 !== window }.sumOfDouble { $0.getWeight(parent.orientation) })
        self.share = total > 0 ? weight / total : 1
        self.orientation = parent.orientation
        self.layout = parent.layout
        let siblings = parent.children
        let neighbor = index > 0 ? siblings[index - 1] : siblings.getOrNil(atIndex: index + 1)
        self.neighbor = neighbor
        let neighborWeight = neighbor?.getWeight(parent.orientation) ?? 1
        self.neighborWeight = neighborWeight
        self.shareWithNeighbor = weight + neighborWeight > 0 ? weight / (weight + neighborWeight) : 0.5
        self.isAfterNeighbor = index > 0
    }
}

extension Window {
    var isFloating: Bool { // todo drop. It will be a source of bugs when sticky is introduced
        switch windowParentCases {
            case .floatingWindowsContainer: true
            case .macosFullscreenWindowsContainer: false
            case .macosHiddenAppsWindowsContainer: false
            case .macosMinimizedWindowsContainer: false
            case .macosPopupWindowsContainer: false
            case .tilingContainer: false
            case nil: false
        }
    }

    @discardableResult
    @MainActor
    func bindAsFloatingWindow(to workspace: Workspace) -> BindingData? {
        bind(to: workspace.floatingWindowsContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
    }

    func asMacWindow() -> MacWindow { self as! MacWindow }
}
