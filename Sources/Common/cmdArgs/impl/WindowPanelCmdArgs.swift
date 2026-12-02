public struct WindowPanelCmdArgs: CmdArgs {
    /*conforms*/ public var commonState: CmdArgsCommonState
    fileprivate init(rawArgs: StrArrSlice) { self.commonState = .init(rawArgs) }
    public static let parser: CmdParser<Self> = .init(
        kind: .windowPanel,
        help: window_panel_help_generated,
        flags: [
            "--window-id": windowIdSubArgParser(),
        ],
        posArgs: [],
    )
}

func parseWindowPanelCmdArgs(_ args: StrArrSlice) -> ParsedCmd<WindowPanelCmdArgs> {
    parseSpecificCmdArgs(WindowPanelCmdArgs(rawArgs: args), args)
}
