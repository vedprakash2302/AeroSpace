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
        guard let rect = try? await window.getAxRect(.nonCancellable) else {
            return .fail(io.err("Can't get the size of the window"))
        }
        let area = workspace.workspaceMonitorInfo.visibleRectPaddedByOuterGaps
        let dimension = args.dimension.val
        let width = dimension == .height ? rect.width : resized(rect.width, max: area.width)
        let height = dimension == .width ? rect.height : resized(rect.height, max: area.height)
        let center = rect.center
        let frame = Rect(
            topLeftX: (center.x - width / 2).coerce(in: area.minX ... max(area.minX, area.maxX - width)).rounded(),
            topLeftY: (center.y - height / 2).coerce(in: area.minY ... max(area.minY, area.maxY - height)).rounded(),
            width: width,
            height: height,
        )
        if let window = window as? MacWindow {
            window.placeFloatingWindow(frame, on: workspace)
        } else {
            window.lastFloatingSize = frame.size
            window.setAxFrame(frame.topLeftCorner, frame.size)
        }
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
