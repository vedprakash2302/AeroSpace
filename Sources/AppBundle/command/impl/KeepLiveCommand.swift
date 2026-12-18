import AppKit
import Common

struct KeepLiveCommand: Command {
    let args: KeepLiveCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = true

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        refreshAutoDetectedSharedWindows(force: true)
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        guard let window = target.windowOrNil else {
            return .fail(io.err(noWindowIsFocused))
        }
        let isCurrentlyLive = window.isKeptLive
        let newState: Bool = switch args.toggle {
            case .on: true
            case .off: false
            case .toggle: !isCurrentlyLive
        }
        if newState == isCurrentlyLive {
            switch args.failIfNoop {
                case true: return .fail
                case false:
                    let msg = newState
                        ? "Already kept live. Tip: use --fail-if-noop to exit with non-zero code"
                        : "Already not kept live. Tip: use --fail-if-noop to exit with non-zero code"
                    return .succ(io.err(msg))
            }
        }
        if newState {
            switch window.windowParentCases {
                case .floatingWindowsContainer, .tilingContainer, .macosFullscreenWindowsContainer:
                    if window.scratchpad != nil && window.app.isAppHidden {
                        guard await unhidePopupAppInPlace(window.app) else {
                            return .fail(io.err("Failed to unhide window with ID \(window.windowId)"))
                        }
                    }
                case .macosHiddenAppsWindowsContainer:
                    if window.scratchpad != nil {
                        guard await unhidePopupAppInPlace(window.app) else {
                            return .fail(io.err("Failed to unhide window with ID \(window.windowId)"))
                        }
                    } else {
                        return .fail(io.err("Can't keep a window of a hidden app live"))
                    }
                case .macosMinimizedWindowsContainer:
                    return .fail(io.err("Can't keep a macOS minimized window live"))
                case nil, .macosPopupWindowsContainer:
                    return .fail(io.err(bugPrompt()))
            }
            startKeepingWindowLive(window)
            if isInteractiveUserAction {
                PopupStatusHud.shared.show(
                    symbol: "record.circle.fill",
                    title: "\(window.app.displayName) kept live",
                    subtitle: "Stays visible across apps & workspaces",
                    on: target.workspace.workspaceMonitorInfo,
                )
            }
        } else {
            stopKeepingWindowLive(
                window: window,
                showHud: isInteractiveUserAction,
                monitor: target.workspace.workspaceMonitorInfo,
            )
        }
        return .succ
    }
}
