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
        if newState {
            switch window.windowParentCases {
                case .floatingWindowsContainer:
                    if window.scratchpad != nil && window.app.isAppHidden {
                        guard window.app.unhideApp() else {
                            return .fail(io.err("Failed to unhide window with ID \(window.windowId)"))
                        }
                    }
                case .tilingContainer:
                    if window.scratchpad != nil && window.app.isAppHidden {
                        guard window.app.unhideApp() else {
                            return .fail(io.err("Failed to unhide window with ID \(window.windowId)"))
                        }
                    }
                    window.bindAsFloatingWindow(to: target.workspace) // Sticky windows are always floating
                    if window.scratchpad != nil {
                        window.isFullscreen = false
                        if !restorePreTilingPopupFrame(window, in: target.workspace), let size = window.lastFloatingSize {
                            window.setAxFrame(nil, size)
                        }
                    } else if let size = window.lastFloatingSize {
                        window.setAxFrame(nil, size)
                    }
                case .macosFullscreenWindowsContainer, .macosHiddenAppsWindowsContainer, .macosMinimizedWindowsContainer:
                    return .fail(io.err("Can't make macOS minimized, fullscreen windows or windows of hidden apps sticky"))
                case nil, .macosPopupWindowsContainer:
                    return .fail(io.err(bugPrompt()))
            }
        }
        window.isSticky = newState
        if window.scratchpad != nil {
            clearTiledPopupHiddenForInvisibleWorkspace(pid: window.app.pid)
            if newState { clearTemporarilyTiledPopup(window.windowId) }
            if newState {
                for sibling in siblingScratchpadWindows(of: window) {
                    clearTemporarilyTiledPopup(sibling.windowId)
                    if sibling.parent is TilingContainer {
                        sibling.isFullscreen = false
                        sibling.bindAsFloatingWindow(to: target.workspace)
                        if !restorePreTilingPopupFrame(sibling, in: target.workspace), let size = sibling.lastFloatingSize {
                            sibling.setAxFrame(nil, size)
                        }
                    } else if sibling.nodeWorkspace != target.workspace {
                        sibling.bindAsFloatingWindow(to: target.workspace)
                    }
                    sibling.isSticky = true
                }
                for other in Workspace.all.flatMap(\.allLeafWindowsRecursive)
                    where other !== window && other.app.pid == window.app.pid && other.lifeStatus == .invisible && other.scratchpad != nil
                {
                    clearTemporarilyTiledPopup(other.windowId)
                    if other.parent is TilingContainer, let ws = other.nodeWorkspace {
                        other.isFullscreen = false
                        other.bindAsFloatingWindow(to: ws)
                        other.isSticky = true
                    } else if other.parent is MacosFullscreenWindowsContainer || other.parent is MacosHiddenAppsWindowsContainer {
                        normalizeUnconventionalPopupReturnLayout(other)
                    } else {
                        other.isSticky = true
                    }
                }
                resetMinimizedPopupWindows(pid: window.app.pid, clearTilingLayout: true)
                resetFullscreenPopupWindows(pid: window.app.pid, clearSticky: false, clearTilingLayout: true)
            } else {
                clearStickyOnAllPopupWindows(pid: window.app.pid)
            }
            if newState { window.markAsMostRecentChild() }
            eventLog("Pop-up \(window.logDescription) \(newState ? "pinned open" : "unpinned")")
            if !newState {
                let staysVisible = window.app.isPopupKeptOpen || isPopupAppEffectivelyFocused(pid: window.app.pid, app: window.app)
                if !staysVisible {
                    hidePopupAppIfInactive(window.app, reason: "unpinned")
                } else if isInteractiveUserAction {
                    PopupStatusHud.shared.show(
                        symbol: "rectangle.center.inset.filled",
                        title: "\(window.app.displayName) back to pop-up",
                        subtitle: "Auto-hides when you switch away",
                        on: target.workspace.workspaceMonitorInfo,
                    )
                }
            } else if isInteractiveUserAction {
                PopupStatusHud.shared.show(
                    symbol: "pin.fill",
                    title: "\(window.app.displayName) pinned open",
                    subtitle: "Stays visible across apps & workspaces",
                    on: target.workspace.workspaceMonitorInfo,
                )
            }
        } else if isInteractiveUserAction {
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
