import AppKit
import Common

struct SettingsCommand: Command {
    let args: SettingsCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        SettingsWindowController.shared.show(section: args.section.flatMap(SettingsSection.init(rawValue:)))
        return .succ
    }
}
