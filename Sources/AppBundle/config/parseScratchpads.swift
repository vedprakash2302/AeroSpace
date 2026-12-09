import AppKit
import Common

/// A scratchpad app lives only in the scratchpad: it's hidden (macOS native hide) until summoned, then shown floating
/// over the focused workspace, where it was (see: PopupFrame), and hidden again once something else is focused. See: ScratchpadCommand
struct Scratchpad: Withable, Equatable {
    var appId: String = ""
    var widthPercent: Int = 70
    var heightPercent: Int = 80
}

private let scratchpadParser: [String: any ParserProtocol<Scratchpad>] = [
    "app-id": Parser(\.appId, parseString),
    "width-percent": Parser(\.widthPercent, parsePercent),
    "height-percent": Parser(\.heightPercent, parsePercent),
]

func parseScratchpads(_ raw: OrderedJson, _ backtrace: ConfigBacktrace, _ c: inout ConfigParserContext) -> [String: Scratchpad] {
    guard let table = raw.asDictOrNil else {
        c.errors.append(expectedActualTypeDiagnostic(expected: .table, actual: raw.tomlType, backtrace))
        return [:]
    }
    var result: [String: Scratchpad] = [:]
    var appIds: Set<String> = []
    for (name, rawScratchpad) in table {
        let backtrace = backtrace + .key(name)
        let scratchpad = parseNonEmptyTable(rawScratchpad, Scratchpad(), scratchpadParser, backtrace, &c)
        if scratchpad.appId.isEmpty {
            c.errors.append(.init(backtrace, "'app-id' is mandatory"))
            continue
        }
        if !appIds.insert(scratchpad.appId).inserted {
            c.errors.append(.init(backtrace + .key("app-id"), "The app is already used by another scratchpad"))
            continue
        }
        result[name] = scratchpad
    }
    return result
}

private func parsePercent(_ raw: OrderedJson, _ backtrace: ConfigBacktrace) -> ResOrConfigParseDiagnostic<Int> {
    parseInt(raw, backtrace).flatMap {
        (10 ... 100).contains($0) ? .success($0) : .failure(.init(backtrace, "Must be in [10, 100] range"))
    }
}
