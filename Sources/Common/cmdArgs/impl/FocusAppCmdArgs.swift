public struct FocusAppCmdArgs: CmdArgs {
    /*conforms*/ public var commonState: CmdArgsCommonState
    fileprivate init(rawArgs: StrArrSlice) { self.commonState = .init(rawArgs) }
    public static let parser: CmdParser<Self> = .init(
        kind: .focusApp,
        help: focus_app_help_generated,
        flags: [
            "--no-launch": trueBoolFlag(\.noLaunch),
            "--cycle": trueBoolFlag(\.cycle),
        ],
        posArgs: [newMandatoryPosArgParser(\.app, consumeStrCliArg, placeholder: "<app>")],
    )

    public var noLaunch: Bool = false
    public var cycle: Bool = false
    public var app: Lateinit<String> = .uninitialized
}

func parseFocusAppCmdArgs(_ args: StrArrSlice) -> ParsedCmd<FocusAppCmdArgs> {
    parseSpecificCmdArgs(FocusAppCmdArgs(rawArgs: args), args)
}
