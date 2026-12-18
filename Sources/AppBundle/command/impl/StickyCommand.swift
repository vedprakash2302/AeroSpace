import AppKit
import Common

struct StickyCommand: Command {
    let args: StickyCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = true

    func run(_ env: CmdEnv, _ io: CmdIo) -> BinaryExitCode {
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        guard let window = target.windowOrNil else {
            return .fail(io.err(noWindowIsFocused))
        }
        let newState: Bool = switch args.toggle {
            case .on: true
            case .off: false
            case .toggle: !window.isSticky
        }
        if newState == window.isSticky {
            switch args.failIfNoop {
                case true: return .fail
                case false:
                    let msg = newState
                        ? "Already sticky. Tip: use --fail-if-noop to exit with non-zero code"
                        : "Already not sticky. Tip: use --fail-if-noop to exit with non-zero code"
                    return .succ(io.err(msg))
            }
        }
        if window.scratchpad != nil {
            if newState {
                if isInteractiveUserAction {
                    PopupStatusHud.shared.show(
                        symbol: "pin.slash",
                        title: "\(window.app.displayName) is a pop-up",
                        subtitle: "Use Keep live or Tile for now",
                        on: target.workspace.workspaceMonitorInfo,
                    )
                }
                return .fail(io.err("Pop-up windows can't be pinned. Use 'keep-live' to keep a window live for sharing, or 'layout tiling' to tile it for now"))
            }
            window.isSticky = false
            return .succ
        }
        if newState {
            switch window.windowParentCases {
                case .floatingWindowsContainer, .tilingContainer:
                    if window.parent is TilingContainer {
                        window.bindAsFloatingWindow(to: target.workspace) // Sticky windows are always floating
                        if let size = window.lastFloatingSize { window.setAxFrame(nil, size) }
                    }
                case .macosFullscreenWindowsContainer, .macosHiddenAppsWindowsContainer, .macosMinimizedWindowsContainer:
                    return .fail(io.err("Can't make macOS minimized, fullscreen windows or windows of hidden apps sticky"))
                case nil, .macosPopupWindowsContainer:
                    return .fail(io.err(bugPrompt()))
            }
        }
        window.isSticky = newState
        if isInteractiveUserAction {
            PopupStatusHud.shared.show(
                symbol: newState ? "pin.fill" : "pin.slash",
                title: newState ? "\(window.app.displayName) pinned" : "\(window.app.displayName) unpinned",
                subtitle: newState ? "Visible on every workspace" : nil,
                on: target.workspace.workspaceMonitorInfo,
            )
        }
        return .succ
    }
}

/// Sticky windows are shown on every workspace of their monitor. Instead of being hidden together with the workspace,
/// they follow the visible workspace of the monitor
@MainActor func moveStickyWindowsToVisibleWorkspaces() {
    for workspace in Workspace.all where !workspace.isVisible {
        for window in workspace.floatingWindows where window.isSticky {
            let visibleWorkspace = workspace.workspaceMonitorInfo.visibleWorkspace
            // A sticky window must not become the most recent window of every workspace it visits.
            // Otherwise, switching workspaces would focus the sticky window
            let mru = visibleWorkspace.mostRecentWindowRecursive
            window.bindAsFloatingWindow(to: visibleWorkspace)
            mru?.markAsMostRecentChild()
        }
    }
}
