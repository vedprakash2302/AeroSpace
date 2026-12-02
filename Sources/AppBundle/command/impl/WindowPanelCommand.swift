import AppKit
import Common

struct WindowPanelCommand: Command {
    let args: WindowPanelCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        guard let window = target.windowOrNil else {
            return .fail(io.err(noWindowIsFocused))
        }
        await WindowPanel.shared.toggle(for: window)
        return .succ
    }
}
