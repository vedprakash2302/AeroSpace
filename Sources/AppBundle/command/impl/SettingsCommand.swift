import AppKit
import Common

struct SettingsCommand: Command {
    let args: SettingsCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false

    enum Destination: Equatable {
        case window(SettingsSection?)
        case config
        case previousApp
    }

    /// Only the unqualified keyboard shortcut toggles. CLI calls and explicit destinations always recall.
    func destination(for event: RefreshSessionEvent?, settingsFocused: Bool) -> Destination {
        if args.section == "config" { return .config }
        if args.section == nil, case .hotkeyBinding = event, settingsFocused { return .previousApp }
        return .window(args.section.flatMap(SettingsSection.init(rawValue:)))
    }

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        let settings = SettingsWindowController.shared
        switch destination(for: refreshSessionEvent, settingsFocused: settings.isFocused) {
            case .window(let section): settings.show(section: section)
            case .config:
                settings.show(section: .general)
                SettingsModel.shared.isShowingConfigEditor = true
            case .previousApp: settings.returnToPreviousApp()
        }
        return .succ
    }
}
