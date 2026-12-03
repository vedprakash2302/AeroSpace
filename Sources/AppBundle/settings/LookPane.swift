import AppKit
import Common
import SwiftUI

struct LookPane: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var tray = TrayMenuModel.shared
    @State private var target: GapTarget = .everyDisplay
    @State private var previewsFloating = false

    var body: some View {
        SettingsPane(title: "Appearance", subtitle: "Focused window border, spacing around windows, and menu bar style. Changes preview live.") {
            Section {
                VStack(spacing: 10) {
                    ScreenPreview(model: model, target: target, focusesFloatingWindow: previewsFloating)
                        .frame(height: 260)
                    Picker("Focused window", selection: $previewsFloating) {
                        Text("Tiled window focused").tag(false)
                        Text("Floating window focused").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            Section {
                Toggle("Border around the focused window", isOn: borderEnabled)
                if borderEnabled.wrappedValue {
                    LabeledContent("Thickness") {
                        HStack {
                            Slider(value: intBinding(["focused-border", "width"], default: 0, removeAt: nil), in: 1 ... 12, step: 1)
                            Text("\(model.doc.get(["focused-border", "width"])?.asIntOrNil ?? 0) pt").monospacedDigit().foregroundStyle(.secondary)
                                .frame(width: 40, alignment: .trailing)
                        }
                    }
                    LabeledContent("Corner roundness") {
                        HStack {
                            Slider(value: intBinding(["focused-border", "radius"], default: 10, removeAt: 10), in: 0 ... 24, step: 1)
                            Text("\(model.doc.get(["focused-border", "radius"])?.asIntOrNil ?? 10) pt").monospacedDigit().foregroundStyle(.secondary)
                                .frame(width: 40, alignment: .trailing)
                        }
                    }
                    ColorRow(title: "Color", color: colorBinding(["focused-border", "color"], fallback: FocusedBorderConfig().color))
                    Toggle("Different color for floating windows", isOn: floatingColorEnabled)
                    if floatingColorEnabled.wrappedValue {
                        ColorRow(title: "Floating window color", color: colorBinding(["focused-border", "floating-color"], fallback: FocusedBorderConfig().color))
                    }
                }
            } header: {
                Text("Border")
            } footer: {
                Text("Only around the window you're using. Not while another app is in front, for hidden apps, while you drag a window, or in macOS fullscreen.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                if model.doc.hasBuiltInGaps {
                    Picker("Display", selection: $target) {
                        Text("Other displays").tag(GapTarget.everyDisplay)
                        Text("Built-in display").tag(GapTarget.builtIn)
                    }
                    .pickerStyle(.segmented)
                }
                HStack(spacing: 10) {
                    ForEach(SpacingPreset.all, id: \.title) { preset in
                        PresetButton(preset: preset, isSelected: model.doc.matches(preset, target)) {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { model.doc.apply(preset, target) }
                        }
                    }
                }
                .padding(.vertical, 4)
                GapSlider(title: "Between windows", value: gapBinding(.betweenWindows))
                GapSlider(title: "Screen edges", value: gapBinding(.edges))
                GapSlider(title: "Top edge", value: gapBinding(.top))
                Toggle(isOn: model.binding({ $0.hasBuiltInGaps }, { doc, isOn in doc.setHasBuiltInGaps(isOn) })) {
                    RowLabel(title: "Different spacing on the built-in display", detail: "E.g. tighter on a small laptop screen")
                }
                .onChangeCompat(of: model.doc.hasBuiltInGaps) { target = $0 ? .builtIn : .everyDisplay }
                DisclosureGroup("Each side separately") {
                    GapRow(model: model, title: "Between windows, side by side", group: "inner", side: "horizontal")
                    GapRow(model: model, title: "Between windows, one above the other", group: "inner", side: "vertical")
                    GapRow(model: model, title: "Left edge", group: "outer", side: "left")
                    GapRow(model: model, title: "Right edge", group: "outer", side: "right")
                    GapRow(model: model, title: "Top edge", group: "outer", side: "top")
                    GapRow(model: model, title: "Bottom edge", group: "outer", side: "bottom")
                }
            } header: {
                Text("Spacing")
            }
            Section("Menu bar") {
                Picker("Indicator style", selection: $tray.experimentalUISettings.displayStyle) {
                    ForEach(MenuBarStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
            }
        }
        .onAppear {
            model.refreshEnvironment()
            target = model.doc.hasBuiltInGaps && model.displays.contains(where: \.isBuiltIn) && model.displays.count == 1 ? .builtIn : .everyDisplay
        }
    }

    private func gapBinding(_ kind: GapKind) -> Binding<Double> {
        model.binding({ Double($0.gapValue(kind, target)) }, { $0.setGapValue(Int($1), kind, target) })
    }

    private var borderEnabled: Binding<Bool> {
        model.binding(
            { ($0.get(["focused-border", "width"])?.asIntOrNil ?? 0) > 0 },
            { doc, isOn in doc.set(["focused-border", "width"], isOn ? .int(4) : nil) },
        )
    }

    private var floatingColorEnabled: Binding<Bool> {
        model.binding(
            { $0.get(["focused-border", "floating-color"]) != nil },
            { doc, isOn in doc.set(["focused-border", "floating-color"], isOn ? .string("#EBCB8B") : nil) },
        )
    }

    /// `removeAt`: the value is removed from the config when it equals the default
    private func intBinding(_ path: [String], default defaultValue: Int, removeAt: Int?) -> Binding<Double> {
        model.binding(
            { Double($0.get(path)?.asIntOrNil ?? defaultValue) },
            { doc, value in
                let int = Int(value)
                doc.set(path, int == removeAt ? nil : .int(Int64(int)))
            },
        )
    }

    private func colorBinding(_ path: [String], fallback: RgbaColor) -> Binding<Color> {
        model.binding(
            { Color(($0.get(path)?.asStringOrNil).flatMap(RgbaColor.parse) ?? fallback) },
            { doc, color in doc.set(path, .string(color.hexString)) },
        )
    }
}

private let presetColors: [String] = ["#88C0D0", "#5E81AC", "#A3BE8C", "#EBCB8B", "#D08770", "#BF616A", "#B48EAD", "#FFFFFF"]

/// A color well with a few suggestions
private struct ColorRow: View {
    let title: String
    @Binding var color: Color

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                ForEach(presetColors, id: \.self) { hex in
                    let swatch = RgbaColor.parse(hex).map(Color.init) ?? .clear
                    Circle()
                        .fill(swatch)
                        .frame(width: 16, height: 16)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(color.hexString == hex ? 0.8 : 0.15), lineWidth: color.hexString == hex ? 2 : 0.5))
                        .onTapGesture { color = swatch }
                }
                ColorPicker(title, selection: $color).labelsHidden()
            }
        }
    }
}

private struct GapSlider: View {
    let title: String
    @Binding var value: Double

    var body: some View {
        LabeledContent(title) {
            HStack {
                Slider(value: $value, in: 0 ... 48, step: 1)
                Text("\(Int(value)) pt").monospacedDigit().foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
            }
        }
    }
}

private struct PresetButton: View {
    let preset: SpacingPreset
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                // Three little windows with the preset's spacing
                GeometryReader { geometry in
                    let gap = CGFloat(preset.betweenWindows) / 3
                    let edge = CGFloat(preset.edges) / 3
                    let width = geometry.size.width - 2 * edge
                    let height = geometry.size.height - 2 * edge
                    ZStack(alignment: .topLeading) {
                        RoundedRectangle(cornerRadius: 2).fill(Color.accentColor.opacity(0.85))
                            .frame(width: (width - gap) / 2, height: height)
                            .offset(x: edge, y: edge)
                        RoundedRectangle(cornerRadius: 2).fill(Color.secondary.opacity(0.5))
                            .frame(width: (width - gap) / 2, height: (height - gap) / 2)
                            .offset(x: edge + (width + gap) / 2, y: edge)
                        RoundedRectangle(cornerRadius: 2).fill(Color.secondary.opacity(0.5))
                            .frame(width: (width - gap) / 2, height: (height - gap) / 2)
                            .offset(x: edge + (width + gap) / 2, y: edge + (height + gap) / 2)
                    }
                }
                .frame(width: 64, height: 40)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.06)))
                Text(preset.title).font(.callout)
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(isSelected ? Color.accentColor.opacity(0.12) : .clear))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.1), lineWidth: isSelected ? 2 : 1),
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A miniature screen with windows, drawn with the configured gaps and border
private struct ScreenPreview: View {
    @ObservedObject var model: SettingsModel
    let target: GapTarget
    let focusesFloatingWindow: Bool

    var body: some View {
        let doc = model.doc
        let screen = previewDisplaySize
        GeometryReader { geometry in
            let scale = min(geometry.size.width / screen.width, geometry.size.height / screen.height)
            let size = CGSize(width: screen.width * scale, height: screen.height * scale)
            let menuBar = 24 * scale
            let inner = CGFloat(doc.gapValue(.betweenWindows, target)) * scale
            let edges = CGFloat(doc.gapValue(.edges, target)) * scale
            let top = CGFloat(doc.gapValue(.top, target)) * scale
            let area = CGRect(x: edges, y: menuBar + top, width: size.width - 2 * edges, height: size.height - menuBar - top - edges)
            let half = (area.width - inner) / 2
            let border = border(doc, scale: scale)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(LinearGradient(
                        colors: [Color(red: 0.14, green: 0.17, blue: 0.23), Color(red: 0.22, green: 0.26, blue: 0.34)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing,
                    ))
                Rectangle().fill(.ultraThinMaterial).frame(width: size.width, height: menuBar)
                MiniWindow(scale: scale, border: focusesFloatingWindow ? nil : border)
                    .frame(width: max(half, 1), height: max(area.height, 1))
                    .offset(x: area.minX, y: area.minY)
                MiniWindow(scale: scale, border: nil)
                    .frame(width: max(half, 1), height: max((area.height - inner) / 2, 1))
                    .offset(x: area.minX + half + inner, y: area.minY)
                MiniWindow(scale: scale, border: nil)
                    .frame(width: max(half, 1), height: max((area.height - inner) / 2, 1))
                    .offset(x: area.minX + half + inner, y: area.minY + (area.height + inner) / 2)
                MiniWindow(scale: scale, border: floatingBorder(doc, scale: scale) ?? border)
                    .frame(width: size.width * 0.36, height: size.height * 0.42)
                    .shadow(color: .black.opacity(0.35), radius: 10 * scale, y: 4 * scale)
                    .scaleEffect(focusesFloatingWindow ? 1 : 0.9)
                    .opacity(focusesFloatingWindow ? 1 : 0)
                    .offset(x: size.width * 0.34, y: size.height * 0.3)
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.black.opacity(0.4), lineWidth: 3))
            .shadow(color: .black.opacity(0.2), radius: 6, y: 3)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: doc.toml)
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: focusesFloatingWindow)
        }
    }

    /// The shape of the display that the gaps are for. It's drawn as if it were 1100 pt wide, so that the gaps and the
    /// border can be seen in the small preview
    private var previewDisplaySize: CGSize {
        let display = target == .builtIn
            ? model.displays.first(where: \.isBuiltIn)
            : model.displays.first { !$0.isBuiltIn } ?? model.displays.first
        let size = display?.frame.size ?? CGSize(width: 1728, height: 1117)
        return CGSize(width: 1100, height: 1100 * size.height / max(size.width, 1))
    }

    private func border(_ doc: ConfigDocument, scale: CGFloat) -> MiniWindow.Border? {
        let width = doc.get(["focused-border", "width"])?.asIntOrNil ?? 0
        if width <= 0 { return nil }
        let color = (doc.get(["focused-border", "color"])?.asStringOrNil).flatMap(RgbaColor.parse) ?? FocusedBorderConfig().color
        let radius = doc.get(["focused-border", "radius"])?.asIntOrNil ?? 10
        return .init(color: Color(color), width: max(CGFloat(width) * scale, 1.5), radius: CGFloat(radius) * scale)
    }

    private func floatingBorder(_ doc: ConfigDocument, scale: CGFloat) -> MiniWindow.Border? {
        guard let border = border(doc, scale: scale),
              let color = (doc.get(["focused-border", "floating-color"])?.asStringOrNil).flatMap(RgbaColor.parse) else { return nil }
        return .init(color: Color(color), width: border.width, radius: border.radius)
    }
}

private struct MiniWindow: View {
    struct Border {
        let color: Color
        let width: CGFloat
        let radius: CGFloat
    }

    let scale: CGFloat
    let border: Border?

    var body: some View {
        let corner = 10 * scale
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4 * scale) {
                ForEach([Color.red, .yellow, .green], id: \.self) { Circle().fill($0.opacity(0.85)).frame(width: 9 * scale, height: 9 * scale) }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9 * scale)
            .frame(height: 26 * scale)
            .frame(maxWidth: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
            // Some lines of text
            VStack(alignment: .leading, spacing: 9 * scale) {
                ForEach([0.7, 0.9, 0.5, 0.8, 0.6], id: \.self) { fraction in
                    GeometryReader { geometry in
                        Capsule().fill(Color.secondary.opacity(0.25)).frame(width: geometry.size.width * fraction)
                    }
                    .frame(height: 6 * scale)
                }
            }
            .padding(14 * scale)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: .controlBackgroundColor))
        }
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .shadow(color: .black.opacity(0.3), radius: 4 * scale, y: 2 * scale)
        .padding(border.map { $0.width } ?? 0)
        .overlay {
            if let border {
                RoundedRectangle(cornerRadius: border.radius + border.width, style: .continuous)
                    .strokeBorder(border.color, lineWidth: border.width)
            }
        }
        .padding(-(border.map { $0.width } ?? 0))
    }
}

// MARK: - Gaps

enum GapTarget: Hashable {
    /// The default value, used on every display without its own value
    case everyDisplay
    case builtIn
}

enum GapKind: CaseIterable {
    case betweenWindows, edges, top

    var sides: [(group: String, side: String)] {
        switch self {
            case .betweenWindows: [("inner", "horizontal"), ("inner", "vertical")]
            case .edges: [("outer", "left"), ("outer", "right"), ("outer", "bottom")]
            case .top: [("outer", "top")]
        }
    }
}

struct SpacingPreset {
    let title: String
    let betweenWindows: Int
    let edges: Int
    let top: Int

    static let all = [
        SpacingPreset(title: "Snug", betweenWindows: 6, edges: 6, top: 4),
        SpacingPreset(title: "Comfortable", betweenWindows: 16, edges: 14, top: 8),
        SpacingPreset(title: "Roomy", betweenWindows: 32, edges: 28, top: 16),
    ]

    func value(_ kind: GapKind) -> Int {
        switch kind {
            case .betweenWindows: betweenWindows
            case .edges: edges
            case .top: top
        }
    }
}

private let builtInPattern = "built-in"

extension ConfigDocument {
    func gapValue(_ kind: GapKind, _ target: GapTarget) -> Int { sideGapValue(kind.sides[0], target) }

    private func sideGapValue(_ side: (group: String, side: String), _ target: GapTarget) -> Int {
        let gap = gap(side.group, side.side)
        return switch target {
            case .everyDisplay: gap.defaultValue
            case .builtIn: gap.perMonitor.first { $0.pattern == builtInPattern }?.value ?? gap.defaultValue
        }
    }

    mutating func setGapValue(_ value: Int, _ kind: GapKind, _ target: GapTarget) {
        for (group, side) in kind.sides {
            var gap = gap(group, side)
            switch target {
                case .everyDisplay:
                    gap.defaultValue = value
                case .builtIn:
                    if let index = gap.perMonitor.firstIndex(where: { $0.pattern == builtInPattern }) {
                        gap.perMonitor[index].value = value
                    } else {
                        gap.perMonitor.insert(.init(pattern: builtInPattern, value: value), at: 0)
                    }
            }
            setGap(group, side, gap)
        }
    }

    var hasBuiltInGaps: Bool {
        GapKind.allCases.flatMap(\.sides).contains { gap($0.group, $0.side).perMonitor.contains { $0.pattern == builtInPattern } }
    }

    mutating func setHasBuiltInGaps(_ isOn: Bool) {
        for (group, side) in GapKind.allCases.flatMap(\.sides) {
            var gap = gap(group, side)
            gap.perMonitor.removeAll { $0.pattern == builtInPattern }
            if isOn { gap.perMonitor.insert(.init(pattern: builtInPattern, value: gap.defaultValue), at: 0) }
            setGap(group, side, gap)
        }
    }

    func matches(_ preset: SpacingPreset, _ target: GapTarget) -> Bool {
        GapKind.allCases.allSatisfy { kind in kind.sides.allSatisfy { sideGapValue($0, target) == preset.value(kind) } }
    }

    mutating func apply(_ preset: SpacingPreset, _ target: GapTarget) {
        for kind in GapKind.allCases { setGapValue(preset.value(kind), kind, target) }
    }
}

struct GapRow: View {
    @ObservedObject var model: SettingsModel
    let title: String
    let group: String
    let side: String

    private var gap: Binding<GapDraft> {
        model.binding({ $0.gap(group, side) }, { $0.setGap(group, side, $1) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                if !gap.wrappedValue.perMonitor.isEmpty { Text("Other displays").foregroundStyle(.secondary).font(.caption) }
                NumberField(value: gap.defaultValue)
                Menu {
                    ForEach(["built-in", "main", "secondary"] + model.displays.map(\.name), id: \.self) { pattern in
                        Button(pattern) { gap.wrappedValue.perMonitor.append(.init(pattern: pattern, value: gap.wrappedValue.defaultValue)) }
                    }
                } label: {
                    Image(systemName: "display")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Use a different value on a particular display")
            }
            ForEach(gap.wrappedValue.perMonitor.indices, id: \.self) { index in
                HStack {
                    Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
                    TextField("Display pattern", text: Binding(
                        get: { gap.wrappedValue.perMonitor.indices.contains(index) ? gap.wrappedValue.perMonitor[index].pattern : "" },
                        set: { if gap.wrappedValue.perMonitor.indices.contains(index) { gap.wrappedValue.perMonitor[index].pattern = $0 } },
                    ))
                    .labelsHidden()
                    .frame(maxWidth: 220)
                    Spacer()
                    NumberField(value: Binding(
                        get: { gap.wrappedValue.perMonitor.indices.contains(index) ? gap.wrappedValue.perMonitor[index].value : 0 },
                        set: { if gap.wrappedValue.perMonitor.indices.contains(index) { gap.wrappedValue.perMonitor[index].value = $0 } },
                    ))
                    Button {
                        if gap.wrappedValue.perMonitor.indices.contains(index) { gap.wrappedValue.perMonitor.remove(at: index) }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }
}

struct NumberField: View {
    @Binding var value: Int
    var range: ClosedRange<Int> = 0 ... 500

    var body: some View {
        HStack(spacing: 2) {
            TextField("Value", value: $value, format: .number)
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(width: 52)
            Stepper("", value: $value, in: range).labelsHidden()
        }
    }
}
