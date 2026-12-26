import AppKit
import Common

struct ResizeCommand: Command {
    let args: ResizeCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = true

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        if let window = target.windowOrNil, window.parent is FloatingWindowsContainer {
            return await resizeFloatingWindow(window, io)
        }

        let candidates = target.windowOrNil?.parentsWithSelf
            .filter { ($0.parent as? TilingContainer)?.layout == .tiles }
            .filter {
                guard let parent = $0.parent as? TilingContainer else { return false }
                return switch parent.lifeStatus {
                    case .alive: true
                    case .mustBeFlattened, .deadOrInvisible: false
                }
            }
            ?? []

        let orientation: Orientation?
        let parent: TilingContainer?
        let node: TreeNode?
        switch args.dimension.val {
            case .width:
                orientation = .h
                node = candidates.first(where: { ($0.parent as? TilingContainer)?.orientation == orientation })
                parent = node?.parent as? TilingContainer
            case .height:
                orientation = .v
                node = candidates.first(where: { ($0.parent as? TilingContainer)?.orientation == orientation })
                parent = node?.parent as? TilingContainer
            case .smart:
                node = candidates.first
                parent = node?.parent as? TilingContainer
                orientation = parent?.orientation
            case .smartOpposite:
                orientation = (candidates.first?.parent as? TilingContainer)?.orientation.opposite
                node = candidates.first(where: { ($0.parent as? TilingContainer)?.orientation == orientation })
                parent = node?.parent as? TilingContainer
        }
        guard let parent else {
            return .fail(io.err("Nothing to resize: the window has no neighbour to take the space from"))
        }
        guard let orientation else { return .fail }
        guard let node else { return .fail }
        let diff: CGFloat = switch args.units.val {
            case .set(let unit): CGFloat(unit) - node.getWeight(orientation)
            case .add(let unit): CGFloat(unit)
            case .subtract(let unit): -CGFloat(unit)
        }

        let inhabitedSiblings = parent.inhabitedChildren.filter { $0 != node }
        guard let childDiff = diff.div(inhabitedSiblings.count) else { return .fail }
        for sibling in inhabitedSiblings {
            sibling.setWeight(parent.orientation, sibling.getWeight(parent.orientation) - childDiff)
        }

        node.setWeight(orientation, node.getWeight(orientation) + diff)
        return .succ
    }

    /// Floating and pinned windows have no neighbours to share space with: their own size changes. `smart` and
    /// `smart-opposite` change both width and height. The window keeps its centre and stays inside the screen
    @MainActor private func resizeFloatingWindow(_ window: Window, _ io: CmdIo) async -> BinaryExitCode {
        guard let workspace = window.nodeWorkspace else { return .fail(io.err(bugPrompt())) }
        let pressed = ContinuousClock.now
        let mac = window as? MacWindow
        let wasParked = mac?.isHiddenInCorner == true
        let wasVisible = workspace.isVisible
        let nativeId = mac?.macApp.nativeWindowId(of: window.windowId)
        func stillFloating() -> Bool {
            window.nodeWorkspace === workspace && window.isFloating && window.lifeStatus == .alive &&
                workspace.isVisible == wasVisible && (mac?.isHiddenInCorner == true) == wasParked &&
                mac?.borderVisibility.canVerify != false && mac?.macApp.nativeWindowId(of: window.windowId) == nativeId &&
                !window.isHiddenPopup
        }
        // Concurrent relative presses would otherwise read the same starting size and lose a step.
        // Only serialize this window, through the last possible recenter, never through the border fade.
        let id = ObjectIdentifier(window)
        if Self.resizeWaiters[id] == nil {
            Self.resizeWaiters[id] = []
        } else {
            await withCheckedContinuation { Self.resizeWaiters[id, default: []].append($0) }
        }
        defer {
            if Self.resizeWaiters[id]?.isEmpty == false {
                Self.resizeWaiters[id]?.removeFirst().resume()
            } else {
                Self.resizeWaiters[id] = nil
            }
        }
        guard stillFloating(), mac == nil || nativeId != nil else { return .succ }
        let started = ContinuousClock.now
        let monitor = workspace.workspaceMonitorInfo
        // A window of a workspace that isn't shown waits in a corner: it's resized around where it comes back to.
        let initialJob = mac?.macApp.latestFrameJob(window.windowId)
        let observed = !wasParked && nativeId != nil && WindowOrderObserver.shared.observedIds.first == nativeId
        let verified: Rect? = if let mac, observed {
            await FocusedWindowBorder.shared.startingFrameForResize(mac)
        } else { nil }
        let initial: Rect? = if wasParked {
            mac?.floatingFrameAfterUnhide(monitorRect: monitor.rect)
        } else if let verified {
            verified
        } else {
            try? await window.getAxRect(.nonCancellable)
        }
        guard let rect = initial else { return .fail(io.err("Can't get the size of the window")) }
        guard stillFloating(), mac?.macApp.latestFrameJob(window.windowId) === initialJob else { return .succ }
        let read = ContinuousClock.now
        let area = monitor.visibleRectPaddedByOuterGaps
        let dimension = args.dimension.val
        let wanted = CGSize(
            width: dimension == .height ? rect.width : resized(rect.width, max: area.width),
            height: dimension == .width ? rect.height : resized(rect.height, max: area.height),
        )
        let center = rect.center
        func centred(_ size: CGSize) -> Rect {
            Rect(
                topLeftX: (center.x - size.width / 2).coerce(in: area.minX ... max(area.minX, area.maxX - size.width)).rounded(),
                topLeftY: (center.y - size.height / 2).coerce(in: area.minY ... max(area.minY, area.maxY - size.height)).rounded(),
                width: size.width,
                height: size.height,
            )
        }
        let wantedFrame = centred(wanted)
        let borderResize = !wasParked && wantedFrame != rect
            ? FocusedWindowBorder.shared.willResizeFloatingWindow(window, to: wantedFrame)
            : nil
        defer { if let borderResize { FocusedWindowBorder.shared.didResizeFloatingWindow(borderResize) } }
        // Moved along with the new size: an app may not grow a window past the screen edge. A hidden window stays in its corner
        if let mac, !wasParked {
            mac.macApp.setAxFrame(window.windowId, wantedFrame.topLeftCorner, wanted, previousRect: rect,
                                  floatingResize: verified == nil ? .accessibility : .windowServer)
        } else {
            window.setAxFrame(wasParked ? nil : wantedFrame.topLeftCorner, wanted)
        }
        let job = mac?.macApp.latestFrameJob(window.windowId)
        func stillCurrent() -> Bool { stillFloating() && mac?.macApp.latestFrameJob(window.windowId) === job }
        // An exact, live match after the write needs no second trip to the app. A partial frame or
        // an app-imposed minimum still needs its real size before we can center it.
        if let mac, observed, borderResize != nil {
            await mac.macApp.waitForResize(window.windowId)
            guard stillCurrent() else { return .succ }
        }
        let waitEnded = ContinuousClock.now
        // The app may keep the window bigger than asked, e.g. at its minimum size: that size is centred, not the one asked for
        let measuredSize: CGSize?
        if let mac, observed, let borderResize {
            measuredSize = await sizeAfterResize(mac, borderResize)
        } else {
            measuredSize = try? await window.getAxSize(.nonCancellable)
        }
        guard stillCurrent() else { return .succ }
        let size = measuredSize ?? wanted
        let measured = ContinuousClock.now
        if measured - pressed >= .milliseconds(80) {
            // The write can finish during a fallback AX query, after the bounded wait expired.
            let applied = max(read, mac?.macApp.frameAppliedAt(window.windowId) ?? waitEnded)
            func ms(_ duration: Duration) -> Int { Int(duration / .milliseconds(1)) }
            eventLog("Slow floating resize: \(ms(measured - pressed)) ms (queued: \(ms(started - pressed)), initial frame: \(ms(read - started)), " +
                "request and wait: \(ms(applied - read)), size readback: \(ms(measured - applied)))")
        }
        let frame = size == wanted ? wantedFrame : centred(size)
        if let window = window as? MacWindow {
            window.placeFloatingWindow(frame, on: workspace)
        } else {
            window.lastFloatingSize = frame.size
            window.setAxFrame(frame.topLeftCorner, frame.size)
        }
        onWindowResizedByUser(window, to: frame.size, width: dimension != .height, height: dimension != .width)
        // Unless it's already as big or small as it gets
        if frame.topLeftCorner != rect.topLeftCorner || frame.size != rect.size { forgetFloatingFill(window) }
        return .succ
    }

    @MainActor private static var resizeWaiters: [ObjectIdentifier: [CheckedContinuation<Void, Never>]] = [:]

    @MainActor private func sizeAfterResize(_ window: MacWindow, _ resize: FloatingResizeRequest) async -> CGSize? {
        let border = FocusedWindowBorder.shared
        if let frame = border.currentFrameForResize(window, completing: resize) { return frame.size }
        let result = await firstResizeMeasurement(preferObservation: resize.preferObservation) {
            try? await window.getAxSize(.cancellable)
        } observation: {
            await border.waitForResizeConfirmation(window, resize)
        }
        // A cancelled parent still owns the write and must finish centering a clamped window.
        if result == nil, Task.isCancelled { return try? await window.getAxSize(.nonCancellable) }
        return result
    }

    private func resized(_ length: CGFloat, max: CGFloat) -> CGFloat {
        let newLength: CGFloat = switch args.units.val {
            case .set(let unit): CGFloat(unit)
            case .add(let unit): length + CGFloat(unit)
            case .subtract(let unit): length - CGFloat(unit)
        }
        return newLength.coerce(in: min(minFloatingWindowLength, max) ... max).rounded()
    }
}

private let minFloatingWindowLength: CGFloat = 120

/// Only a confirmed measurement wins. In particular, a missing or partial observation leaves the
/// AX read running, and a quick AX response never waits for the WindowServer notification.
@MainActor func firstResizeMeasurement(
    preferObservation: Bool,
    readSize: @escaping @MainActor @Sendable () async -> CGSize?,
    observation: @escaping @MainActor @Sendable () async -> CGSize?,
) async -> CGSize? {
    await withTaskGroup(of: CGSize?.self) { group in
        group.addTask { @Sendable @MainActor in
            // An AX call already in progress can keep the app thread busy even after cancellation.
            // If the last press beat a slow reply, let the next frame notification get there first.
            if preferObservation {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return nil }
            }
            return await readSize()
        }
        group.addTask { @Sendable @MainActor in await observation() }
        for await size in group {
            if let size {
                group.cancelAll()
                return size
            }
        }
        return nil
    }
}
