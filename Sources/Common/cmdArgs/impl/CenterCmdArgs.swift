public struct CenterCmdArgs: CmdArgs {
    /*conforms*/ public var commonState: CmdArgsCommonState
    fileprivate init(rawArgs: StrArrSlice) { self.commonState = .init(rawArgs) }
    public static let parser: CmdParser<Self> = .init(
        kind: .center,
        help: center_help_generated,
        flags: [
            "--window-id": windowIdSubArgParser(),
        ],
        posArgs: [],
    )
}

func parseCenterCmdArgs(_ args: StrArrSlice) -> ParsedCmd<CenterCmdArgs> {
    parseSpecificCmdArgs(CenterCmdArgs(rawArgs: args), args)
}
