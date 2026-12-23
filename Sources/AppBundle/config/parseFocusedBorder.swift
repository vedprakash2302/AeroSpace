import AppKit
import Common

/// Border drawn around the focused window. Disabled unless `width` is positive. See: FocusedWindowBorder
struct FocusedBorderConfig: Withable, Equatable {
    var width: Int = 0
    var color: RgbaColor = RgbaColor(red: 0x88, green: 0xC0, blue: 0xD0, alpha: 0xFF)
    var floatingColor: RgbaColor? = nil
    var radius: Int = 10

    var isEnabled: Bool { width > 0 }

    /// Only one window is outlined at a time: adjacent tiles share one strip, not two. Keep the saved
    /// spacing intact so reducing or disabling the border restores the user's smaller gaps.
    func effectiveGap(_ configured: Int) -> Int { isEnabled ? max(configured, width) : configured }
}

struct RgbaColor: Equatable, Sendable {
    let red: UInt8
    let green: UInt8
    let blue: UInt8
    let alpha: UInt8

    /// Parses `#RRGGBB` and `#RRGGBBAA`
    static func parse(_ raw: String) -> RgbaColor? {
        guard raw.hasPrefix("#") else { return nil }
        let hex = raw.dropFirst()
        guard hex.count == 6 || hex.count == 8, let value = UInt32(hex, radix: 16) else { return nil }
        let rgba = hex.count == 6 ? value << 8 | 0xFF : value
        return RgbaColor(
            red: UInt8(truncatingIfNeeded: rgba >> 24),
            green: UInt8(truncatingIfNeeded: rgba >> 16),
            blue: UInt8(truncatingIfNeeded: rgba >> 8),
            alpha: UInt8(truncatingIfNeeded: rgba),
        )
    }

    var nsColor: NSColor {
        NSColor(
            srgbRed: CGFloat(red) / 255,
            green: CGFloat(green) / 255,
            blue: CGFloat(blue) / 255,
            alpha: CGFloat(alpha) / 255,
        )
    }
}

private let focusedBorderParser: [String: any ParserProtocol<FocusedBorderConfig>] = [
    "width": Parser(\.width) { parseIntInRange($0, $1, 0 ... 32) },
    "color": Parser(\.color, parseColor),
    "floating-color": Parser(\.floatingColor) { raw, backtrace in parseColor(raw, backtrace).map(Optional.some) },
    "radius": Parser(\.radius) { parseIntInRange($0, $1, 0 ... 64) },
]

func parseFocusedBorder(_ raw: OrderedJson, _ backtrace: ConfigBacktrace, _ c: inout ConfigParserContext) -> FocusedBorderConfig {
    parseNonEmptyTable(raw, FocusedBorderConfig(), focusedBorderParser, backtrace, &c)
}

private func parseColor(_ raw: OrderedJson, _ backtrace: ConfigBacktrace) -> ResOrConfigParseDiagnostic<RgbaColor> {
    parseString(raw, backtrace).flatMap {
        RgbaColor.parse($0).toResult(.init(backtrace, "Can't parse color '\($0)'. Expected '#RRGGBB' or '#RRGGBBAA'"))
    }
}

private func parseIntInRange(_ raw: OrderedJson, _ backtrace: ConfigBacktrace, _ range: ClosedRange<Int>) -> ResOrConfigParseDiagnostic<Int> {
    parseInt(raw, backtrace).flatMap {
        range.contains($0) ? .success($0) : .failure(.init(backtrace, "Must be in [\(range.lowerBound), \(range.upperBound)] range"))
    }
}
