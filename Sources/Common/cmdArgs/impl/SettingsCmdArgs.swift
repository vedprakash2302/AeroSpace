public struct SettingsCmdArgs: CmdArgs {
    /*conforms*/ public var commonState: CmdArgsCommonState
    fileprivate init(rawArgs: StrArrSlice) { self.commonState = .init(rawArgs) }
    public static let parser: CmdParser<Self> = .init(
        kind: .settings,
        help: settings_help_generated,
        flags: [:],
        posArgs: [ArgParser(\.section, parseSettingsSection)],
    )

    public var section: String? = nil
}

/// Sections of the Settings window, in the order they're shown
/// `config` is the config file editor
public let settingsSectionNames = ["apps", "shortcuts", "automations", "layout", "workspaces", "look", "general", "config"]

func parseSettingsCmdArgs(_ args: StrArrSlice) -> ParsedCmd<SettingsCmdArgs> {
    parseSpecificCmdArgs(SettingsCmdArgs(rawArgs: args), args)
}

private func parseSettingsSection(i: PosArgParserInput) -> ParsedCliArgs<String?> {
    settingsSectionNames.contains(i.arg)
        ? .succ(i.arg, advanceBy: 1)
        : .fail("Can't parse '\(i.arg)'. Possible values: \(settingsSectionNames.joined(separator: "|"))", advanceBy: 1)
}
