import AppKit
import Common

/// Sizes along a container's orientation, changed so that each child gets at least its minimum. The space comes from
/// the children that have more than their minimum, in proportion to how much more. If there isn't enough space, the
/// children keep their minimum and the last ones stick out
func fitMinimumSizes(_ sizes: [CGFloat], minimums: [CGFloat]) -> [CGFloat] {
    let needed = zip(sizes, minimums).reduce(CGFloat(0)) { $0 + max(0, $1.1 - $1.0) }
    if needed <= 0 { return sizes }
    let slack = zip(sizes, minimums).map { max(0, $0 - $1) }
    let totalSlack = slack.reduce(0, +)
    let taken = min(needed, totalSlack)
    return sizes.indices.map { i in
        if sizes[i] < minimums[i] { return minimums[i] }
        return totalSlack > 0 ? sizes[i] - slack[i] / totalSlack * taken : sizes[i]
    }
}

extension TreeNode {
    /// The smallest size of the node along the orientation, so that every window in it gets its minimum size
    @MainActor func minimumSize(_ orientation: Orientation, innerGap: CGFloat) -> CGFloat {
        switch nodeCases {
            case .window(let window):
                return orientation == .h ? window.learnedMinimumSize.width : window.learnedMinimumSize.height
            case .tilingContainer(let container):
                let children = container.inhabitedChildren.map { $0.minimumSize(orientation, innerGap: innerGap) }
                if container.layout == .tiles && container.orientation == orientation {
                    let windowsWithMinimum = children.filter { $0 > 0 }
                    return windowsWithMinimum.isEmpty ? 0 : children.reduce(0, +) + innerGap * CGFloat(children.count - 1)
                }
                return children.max() ?? 0
            default:
                return 0
        }
    }
}

extension Window {
    /// Returns true if the learned minimum size changed
    @MainActor func learnMinimumSize(actual: CGSize, slot: CGSize) -> Bool {
        let tolerance: CGFloat = 2
        func learned(_ actual: CGFloat, _ slot: CGFloat, _ known: CGFloat) -> CGFloat {
            if actual > slot + tolerance { return actual } // The app didn't let the window be smaller
            if actual < known - tolerance { return actual } // It can be smaller than was thought
            return known
        }
        let new = CGSize(
            width: learned(actual.width, slot.width, learnedMinimumSize.width),
            height: learned(actual.height, slot.height, learnedMinimumSize.height),
        )
        if new == learnedMinimumSize { return false }
        learnedMinimumSize = new
        if let appKey = app.rawAppBundleId { rememberMinimumSize(new, appKey: appKey) }
        return true
    }
}

// MARK: - Remembered across restarts

/// A new window starts with the minimum size learned for its app. Not more than the window's own size: a window can't
/// be smaller than its minimum, and other windows of the app, e.g. a compose window, can have a smaller one
func startingMinimumSize(remembered: CGSize, windowSize: CGSize?) -> CGSize {
    guard let windowSize else { return .zero }
    return CGSize(width: min(remembered.width, windowSize.width), height: min(remembered.height, windowSize.height))
}

private struct RememberedSize: Codable, Equatable {
    var width: Double
    var height: Double
}

private var minimumSizesFileUrl: URL {
    FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/state/aerospace/minimum-sizes.json")
}

@MainActor private var _rememberedMinimumSizes: [String: RememberedSize]? = nil
@MainActor private var saveMinimumSizesJob: Task<(), any Error>? = nil

/// By app bundle ID
@MainActor private var rememberedMinimumSizes: [String: RememberedSize] {
    get {
        if let _rememberedMinimumSizes { return _rememberedMinimumSizes }
        let loaded = isUnitTest ? [:] : (try? Data(contentsOf: minimumSizesFileUrl))
            .flatMap { try? JSONDecoder().decode([String: RememberedSize].self, from: $0) } ?? [:]
        _rememberedMinimumSizes = loaded
        return loaded
    }
    set {
        _rememberedMinimumSizes = newValue
        if isUnitTest { return }
        saveMinimumSizesJob?.cancel()
        saveMinimumSizesJob = Task.startUnstructured { @MainActor in
            try await Task.sleep(for: .seconds(2))
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(newValue)
            try FileManager.default.createDirectory(at: minimumSizesFileUrl.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: minimumSizesFileUrl, options: .atomic)
        }
    }
}

@MainActor func rememberedMinimumSize(appKey: String) -> CGSize {
    rememberedMinimumSizes[appKey].map { CGSize(width: $0.width, height: $0.height) } ?? .zero
}

/// The biggest one of the app's windows is kept, which is usually its main window
@MainActor private func rememberMinimumSize(_ size: CGSize, appKey: String) {
    let old = rememberedMinimumSizes[appKey] ?? RememberedSize(width: 0, height: 0)
    let new = RememberedSize(width: max(old.width, size.width), height: max(old.height, size.height))
    if new != old { rememberedMinimumSizes[appKey] = new }
}

@MainActor private var minimumSizeCheck: Task<(), any Error>? = nil

/// Some apps don't let their windows be as small as their tiling slot. Then the window sticks out of its slot, over its
/// neighbor or off the screen. A moment after the layout, when the apps have resized their windows, the sizes are
/// compared to the slots, and the layout runs again with the minimum sizes that were learned
@MainActor func checkMinimumSizesAfterLayout() {
    if isUnitTest { return }
    minimumSizeCheck?.cancel()
    minimumSizeCheck = Task.startUnstructured { @MainActor in
        try await Task.sleep(for: .milliseconds(350))
        guard TrayMenuModel.shared.isEnabled, currentlyManipulatedWithMouseWindowId == nil, !isLeftMouseButtonDown else { return }
        let windows = globalUnsortedMonitorInfos
            .flatMap { $0.visibleWorkspace.rootTilingContainer.allLeafWindowsRecursive }
            .filter { $0.lifeStatus == .alive && !$0.isFullscreen && $0.lastAppliedLayoutPhysicalRect != nil }
        let first = try await windows.mapConcurrentlyOnMain(.cancellable) { try await $0.getAxSize(.cancellable) }
        try await Task.sleep(for: .milliseconds(150))
        let second = try await windows.mapConcurrentlyOnMain(.cancellable) { try await $0.getAxSize(.cancellable) }
        var isChanged = false
        for (index, window) in windows.enumerated() {
            // Only sizes that settled. A window that is still being resized would teach a wrong minimum
            guard let actual = second[index], actual == first[index], let slot = window.lastAppliedLayoutPhysicalRect else { continue }
            if window.learnMinimumSize(actual: actual, slot: slot.size) { isChanged = true }
        }
        if isChanged { scheduleCancellableCompleteRefreshSession(.globalObserver("minimumSizeLearned")) }
    }
}
