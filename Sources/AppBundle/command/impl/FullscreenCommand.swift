import AppKit
import Common

struct FullscreenCommand: Command {
    let args: FullscreenCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        guard let window = target.windowOrNil else {
            return .fail(io.err(noWindowIsFocused))
        }
        // A floating window only fills the screen once. The next time, it goes back to where it was. See: FloatingFill
        let floatingWorkspace = window.parent is FloatingWindowsContainer && !window.isFullscreen ? window.nodeWorkspace : nil
        if floatingWorkspace != nil { checkFloatingFill(window) }
        let isFullscreen = floatingWorkspace != nil ? isFilledFloatingWindow(window) : window.isFullscreen
        let newState: Bool = switch args.toggle {
            case .on: true
            case .off: false
            case .toggle: !isFullscreen
        }
        if newState == isFullscreen {
            switch args.failIfNoop {
                case true: return .fail
                case false:
                    let msg = newState
                        ? "Already fullscreen. Tip: use --fail-if-noop to exit with non-zero code"
                        : "Already not fullscreen. Tip: use --fail-if-noop to exit with non-zero code"
                    return .succ(io.err(msg))
            }
        }
        if let floatingWorkspace {
            guard await fillFloatingWindow(window, newState, on: floatingWorkspace, noOuterGaps: args.noOuterGaps) else {
                return .fail(io.err("Can't get the size of the window"))
            }
        } else {
            window.isFullscreen = newState
            window.noOuterGapsInFullscreen = args.noOuterGaps
        }

        // Focus on its own workspace
        window.markAsMostRecentChild()
        return .succ
    }
}

let noWindowIsFocused = "No window is focused"
