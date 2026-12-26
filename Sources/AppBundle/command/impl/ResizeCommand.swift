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
        let monitor = workspace.workspaceMonitorInfo
        // A window of a workspace that isn't shown waits in a corner: it's resized around where it comes back to
        let hiddenRect = (window as? MacWindow).flatMap { $0.isHiddenInCorner ? $0.floatingFrameAfterUnhide(monitorRect: monitor.rect) : nil }
        let shownRect = hiddenRect == nil ? try? await window.getAxRect(.nonCancellable) : nil
        guard let rect = hiddenRect ?? shownRect else {
            return .fail(io.err("Can't get the size of the window"))
        }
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
        let borderResize = hiddenRect == nil && wantedFrame != rect
            ? FocusedWindowBorder.shared.willResizeFloatingWindow(window, to: wantedFrame)
            : nil
        // Moved along with the new size: an app may not grow a window past the screen edge. A hidden window stays in its corner
        window.setAxFrame(hiddenRect == nil ? wantedFrame.topLeftCorner : nil, wanted)
        // The app may keep the window bigger than asked, e.g. at its minimum size: that size is centred, not the one asked for
        let size = (try? await window.getAxSize(.nonCancellable)) ?? wanted
        let frame = size == wanted ? wantedFrame : centred(size)
        if let window = window as? MacWindow {
            window.placeFloatingWindow(frame, on: workspace)
        } else {
            window.lastFloatingSize = frame.size
            window.setAxFrame(frame.topLeftCorner, frame.size)
        }
        if let borderResize { FocusedWindowBorder.shared.didResizeFloatingWindow(borderResize) }
        onWindowResizedByUser(window, to: frame.size, width: dimension != .height, height: dimension != .width)
        // Unless it's already as big or small as it gets
        if frame.topLeftCorner != rect.topLeftCorner || frame.size != rect.size { forgetFloatingFill(window) }
        return .succ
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
