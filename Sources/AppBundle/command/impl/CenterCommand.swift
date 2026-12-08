import AppKit
import Common

struct CenterCommand: Command {
    let args: CenterCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = true

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        guard let window = target.windowOrNil else { return .fail(io.err(noWindowIsFocused)) }
        guard window.parent is FloatingWindowsContainer, let workspace = window.nodeWorkspace else {
            return .fail(io.err("Only a floating window can be centered. A tiled window is placed by the layout"))
        }
        // A window of a workspace that isn't shown waits in a corner: it's centered where it comes back to
        let hiddenRect = (window as? MacWindow).flatMap {
            $0.isHiddenInCorner ? $0.floatingFrameAfterUnhide(monitorRect: workspace.workspaceMonitorInfo.rect) : nil
        }
        let shownRect = hiddenRect == nil ? try? await window.getAxRect(.nonCancellable) : nil
        guard let rect = hiddenRect ?? shownRect else { return .fail(io.err("Can't get the size of the window")) }
        centerFloatingWindow(window, size: rect.size, on: workspace)
        return .succ
    }
}

/// Puts the floating window in the middle of its monitor, where a pop-up is shown. See: scratchpadFrame
@MainActor func centerFloatingWindow(_ window: Window, size: CGSize, on workspace: Workspace) {
    let frame = centeredFrame(size, in: workspace.workspaceMonitorInfo.visibleRect)
    if let window = window as? MacWindow {
        window.placeFloatingWindow(frame, on: workspace)
    } else {
        window.lastFloatingSize = frame.size
        window.setAxFrame(frame.topLeftCorner, frame.size)
    }
}

/// A window that's bigger than `area` starts at its top left corner
func centeredFrame(_ size: CGSize, in area: Rect) -> Rect {
    Rect(
        topLeftX: (area.topLeftX + max(0, area.width - size.width) / 2).rounded(),
        topLeftY: (area.topLeftY + max(0, area.height - size.height) / 2).rounded(),
        width: size.width,
        height: size.height,
    )
}
