import AppKit
import Common

/// Windows that open while their app already has a tiled window, e.g. a second window or a meeting. See: handleExtraWindow
struct ExtraWindowsConfig: Withable, Equatable {
    /// App IDs. Their other windows tile like the main window. Other apps' float at their own size, over the tiles
    var tileApps: [String] = []
    /// App IDs. Their call and meeting windows float on every workspace, docked in a corner
    var callsFollowApps: [String] = defaultCallsFollowApps
}

let defaultCallsFollowApps = ["com.microsoft.teams2", "us.zoom.xos"]

private let extraWindowsParser: [String: any ParserProtocol<ExtraWindowsConfig>] = [
    "tile-apps": Parser(\.tileApps, parseArrayOfStrings),
    "calls-follow-apps": Parser(\.callsFollowApps, parseArrayOfStrings),
]

func parseExtraWindows(_ raw: OrderedJson, _ backtrace: ConfigBacktrace, _ c: inout ConfigParserContext) -> ExtraWindowsConfig {
    parseNonEmptyTable(raw, ExtraWindowsConfig(), extraWindowsParser, backtrace, &c)
}
