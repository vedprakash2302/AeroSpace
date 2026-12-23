import Common
import Foundation

enum GapTarget: Hashable {
    case everyDisplay
    case display(String)

    static let builtIn = Self.display("built-in")

    var title: String {
        switch self {
            case .everyDisplay: "Display defaults"
            case .display("built-in"): "Built-in display"
            case .display("main"): "Main display"
            case .display("secondary"): "Secondary display"
            case .display(let name): name
        }
    }
}

enum GapSide: String, CaseIterable {
    case horizontal, vertical, left, right, bottom, top

    var group: String { self == .horizontal || self == .vertical ? "inner" : "outer" }
    var title: String {
        switch self {
            case .horizontal: "Columns"
            case .vertical: "Rows"
            default: rawValue.capitalized
        }
    }
}

enum GapKind: Hashable {
    case betweenWindows, edges, top, side(GapSide)

    var sides: [GapSide] {
        switch self {
            case .betweenWindows: [.horizontal, .vertical]
            case .edges: [.left, .right, .bottom]
            case .top: [.top]
            case .side(let side): [side]
        }
    }

    var title: String {
        switch self {
            case .betweenWindows: "Between windows"
            case .edges: "Sides & bottom"
            case .top: "Below menu bar"
            case .side(let side): side.title
        }
    }
}

struct SpacingPreset: Equatable {
    let title: String
    let betweenWindows: Int
    let edges: Int
    let top: Int

    static let all = [
        SpacingPreset(title: "Snug", betweenWindows: 6, edges: 6, top: 4),
        SpacingPreset(title: "Comfortable", betweenWindows: 16, edges: 14, top: 8),
        SpacingPreset(title: "Roomy", betweenWindows: 32, edges: 28, top: 16),
    ]

    func value(_ side: GapSide) -> Int {
        switch side {
            case .horizontal, .vertical: betweenWindows
            case .left, .right, .bottom: edges
            case .top: top
        }
    }
}

extension ConfigDocument {
    /// Display the live layout value without overwriting a smaller saved value or display override.
    func effectiveGapValue(_ kind: GapKind, _ target: GapTarget) -> Int {
        previewBorder.effectiveGap(gapValue(kind, target))
    }

    func gapValue(_ kind: GapKind, _ target: GapTarget) -> Int {
        let side = kind.sides[0]
        let draft = gap(side.group, side.rawValue)
        switch target {
            case .everyDisplay: return draft.defaultValue
            case .display(let pattern): return draft.perMonitor.first { $0.pattern == pattern }?.value ?? draft.defaultValue
        }
    }

    func canResetGap(_ kind: GapKind, _ target: GapTarget) -> Bool {
        kind.sides.contains { side in
            let draft = gap(side.group, side.rawValue)
            switch target {
                case .everyDisplay: return draft.defaultValue != 0
                case .display(let pattern): return draft.perMonitor.contains { $0.pattern == pattern }
            }
        }
    }

    /// Resetting a display override resumes inheritance instead of copying the current default.
    mutating func setGapValue(_ value: Int?, _ kind: GapKind, _ target: GapTarget) {
        for side in kind.sides {
            var draft = gap(side.group, side.rawValue)
            switch target {
                case .everyDisplay: draft.defaultValue = value ?? 0
                case .display(let pattern):
                    if let value {
                        if let index = draft.perMonitor.firstIndex(where: { $0.pattern == pattern }) {
                            draft.perMonitor[index].value = value
                        } else {
                            draft.perMonitor.insert(.init(pattern: pattern, value: value), at: 0)
                        }
                    } else {
                        draft.perMonitor.removeAll { $0.pattern == pattern }
                    }
            }
            setGap(side.group, side.rawValue, draft)
        }
    }

    var gapPatterns: [String] {
        Set(GapSide.allCases.flatMap { gap($0.group, $0.rawValue).perMonitor.map(\.pattern) }).sorted()
    }

    var hasBuiltInGaps: Bool { gapPatterns.contains("built-in") }

    mutating func resetGaps(_ target: GapTarget) {
        for side in GapSide.allCases { setGapValue(nil, .side(side), target) }
    }

    mutating func setHasBuiltInGaps(_ isOn: Bool) {
        if !isOn { return resetGaps(.builtIn) }
        for side in GapSide.allCases {
            let kind = GapKind.side(side)
            setGapValue(gapValue(kind, .builtIn), kind, .builtIn)
        }
    }

    func usesSeparateGaps(_ target: GapTarget) -> Bool {
        [GapKind.betweenWindows, .edges].contains { kind in
            kind.sides.contains { gapValue(.side($0), target) != gapValue(kind, target) }
        }
    }

    mutating func linkGaps(_ target: GapTarget) {
        for kind in [GapKind.betweenWindows, .edges] {
            let value = gapValue(kind, target)
            for side in kind.sides where gapValue(.side(side), target) != value {
                setGapValue(value, .side(side), target)
            }
        }
    }

    func matches(_ preset: SpacingPreset, _ target: GapTarget) -> Bool {
        GapSide.allCases.allSatisfy { gapValue(.side($0), target) == preset.value($0) }
    }

    mutating func apply(_ preset: SpacingPreset, _ target: GapTarget) {
        for side in GapSide.allCases { setGapValue(preset.value(side), .side(side), target) }
    }
}

/// Coordinates in the miniature desktop. Each gap is independent, just like ResolvedGaps.
struct PreviewGeometry {
    let main: CGRect
    let upper: CGRect
    let lower: CGRect
    let menuHeight: CGFloat
    let regions: [GapSide: CGRect]
    let scale: CGFloat
    let lineWidth: CGFloat

    init(size: CGSize, doc: ConfigDocument, target: GapTarget, editingBorder: Bool = false) {
        let factor = size.width / 1100
        scale = factor
        let menu = 24 * factor
        menuHeight = menu
        // The border editor magnifies thin strokes. Reserve the same space that the canvas will paint.
        let border = doc.previewBorder
        let thickness = CGFloat(border.width)
        let line = editingBorder ? min(thickness, 3 + thickness * factor) : max(1, thickness * factor)
        let minimum = border.isEnabled ? line : 0
        lineWidth = minimum
        func gap(_ side: GapSide, _ dimension: CGFloat) -> CGFloat {
            min(max(CGFloat(doc.gapValue(.side(side), target)) * factor, minimum), dimension * 0.3)
        }
        let left = gap(.left, size.width), right = gap(.right, size.width)
        let top = gap(.top, size.height - menu), bottom = gap(.bottom, size.height - menu)
        let x = gap(.horizontal, size.width), y = gap(.vertical, size.height - menu)
        let width = (size.width - left - right - x) / 2
        let height = size.height - menu - top - bottom
        main = CGRect(x: left, y: menu + top, width: width, height: height)
        upper = CGRect(x: left + width + x, y: menu + top, width: width, height: (height - y) / 2)
        lower = upper.offsetBy(dx: 0, dy: upper.height + y)
        regions = [
            .horizontal: CGRect(x: main.maxX, y: main.minY, width: x, height: height),
            .vertical: CGRect(x: upper.minX, y: upper.maxY, width: width, height: y),
            .top: CGRect(x: left, y: menu, width: width * 2 + x, height: top),
            .bottom: CGRect(x: left, y: main.maxY, width: width * 2 + x, height: bottom),
            .left: CGRect(x: 0, y: main.minY, width: left, height: height),
            .right: CGRect(x: upper.maxX, y: main.minY, width: right, height: height),
        ]
    }
}
