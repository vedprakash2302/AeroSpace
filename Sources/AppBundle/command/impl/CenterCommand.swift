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
        guard let rect = await floatingFrame(window, on: workspace) else { return .fail(io.err("Can't get the size of the window")) }
        centerFloatingWindow(window, size: rect.size, on: workspace)
        return .succ
    }
}

/// Where the floating window is. A window of a workspace that isn't shown waits in a corner: where it comes back to
@MainActor func floatingFrame(_ window: Window, on workspace: Workspace) async -> Rect? {
    if let window = window as? MacWindow, window.isHiddenInCorner {
        return window.floatingFrameAfterUnhide(monitorRect: workspace.workspaceMonitorInfo.rect)
    }
    return try? await window.getAxRect(.nonCancellable)
}

/// Moves the floating window to `rect`, also if its workspace isn't shown. `from`: where it is, if it's known
@MainActor func placeFloating(_ window: Window, _ rect: Rect, on workspace: Workspace, from: Rect? = nil) {
    if let window = window as? MacWindow {
        FocusedWindowBorder.shared.willPlaceFloatingWindow(window, at: rect)
        window.placeFloatingWindow(rect, on: workspace, from: from)
    } else {
        window.lastFloatingSize = rect.size
        window.setAxFrame(rect.topLeftCorner, rect.size)
    }
}

/// Puts the floating window in the middle of its monitor, where a new pop-up is shown. See: scratchpadFrame
@MainActor func centerFloatingWindow(_ window: Window, size: CGSize, on workspace: Workspace) {
    forgetFloatingFill(window)
    placeFloating(window, centeredFrame(size, in: workspace.workspaceMonitorInfo.visibleRect), on: workspace)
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
