import AppKit
import Common
import SwiftUI

enum AppearanceTab: String, CaseIterable {
    case spacing = "Spacing"
    case border = "Focus border"
    case menu = "Menu bar"
}

struct LookPane: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var tray = TrayMenuModel.shared
    @State private var target: GapTarget = .everyDisplay
    @State private var separate = false
    @State private var confirmLink = false
    @State private var highlighted: GapKind?
    @State private var floating = false
    @State private var showPatterns = false
    @AppStorage("lastFocusBorderWidth") private var lastWidth = 4
    @AppStorage("lastFloatingBorderColor") private var lastColor = "#EBCB8B"

    private var spacing: Bool { model.appearanceTab == .spacing }
    private var individual: Bool { separate || model.doc.usesSeparateGaps(target) }
    private var border: FocusedBorderConfig { model.doc.previewBorder }

    var body: some View {
        VStack(spacing: 0) {
            PaneHeaderBar("Appearance") {
                switch model.appearanceTab {
                    case .spacing: displayMenu
                    case .border:
                        SettingReset(title: "focus border", action: border.isEnabled ? { enabled.wrappedValue = false } : nil)
                        Toggle("Show border", isOn: enabled).toggleStyle(.switch).controlSize(.small)
                            .help("Only around the window in use. Hidden while dragging or in macOS full screen.")
                    case .menu:
                        SettingReset(title: "menu bar style", action: tray.experimentalUISettings.displayStyle == .monospacedText ? nil : {
                            tray.experimentalUISettings.displayStyle = .monospacedText
                        })
                }
            }
            PaneTabs(selection: $model.appearanceTab)
            if model.appearanceTab == .menu {
                menuStyles
            } else {
                GeometryReader { proxy in
                    VStack(spacing: 0) {
                        // Keep the desktop outside the scroll view, even with individual gaps or a short window.
                        HStack(spacing: 20) {
                            DesktopPreview(doc: model.doc, target: target, aspect: displayAspect, editingBorder: !spacing,
                                           floating: !spacing && floating, highlighted: spacing ? highlighted : nil)
                            VStack(alignment: .leading, spacing: 8) {
                                if spacing { presets } else { borderPalette }
                            }.frame(width: min(206, max(170, proxy.size.width * 0.3)))
                        }
                        .frame(height: max(152, min(290, proxy.size.height - 204)))
                        .padding(.vertical, 16)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                if spacing { gaps } else { borderControls }
                            }.padding(.bottom, 6)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                    }
                }
            }
        }
        .onAppear {
            model.refreshEnvironment()
            if model.doc.hasBuiltInGaps && model.displays.count == 1 && model.displays.first?.isBuiltIn == true { target = .builtIn }
        }
        .onChange(of: model.appearanceTab) { _, _ in highlighted = nil }
        .onChange(of: target, initial: true) { _, target in
            separate = model.doc.usesSeparateGaps(target)
            highlighted = nil
        }
        // Keep the individual sliders under the pointer when a drag passes through equal values.
        .onChange(of: model.doc.usesSeparateGaps(target)) { _, different in if different { separate = true } }
    }

    private var displayAspect: CGFloat {
        let display: DisplayInfo?
        switch target {
            case .everyDisplay: display = model.displays.first { !$0.isBuiltIn } ?? model.displays.first
            case .display(let pattern):
                let monitor = parseMonitorDescription(pattern).getIgnoringErrorsOrNil()?.resolveMonitorInfo(sortedMonitors: globalSortedMonitorInfos)
                display = model.displays.first { $0.id == monitor?.displayId }
        }
        guard let size = display?.frame.size else { return 1.55 }
        return size.width / max(1, size.height)
    }

    private var displayMenu: some View {
        let patterns = Set(model.doc.gapPatterns + model.displays.filter { !$0.isBuiltIn }.map(\.name))
        return HStack(spacing: 7) {
            SettingHelp("Display defaults apply wherever no override matches. Choose a display to override just the gaps you edit. Reset a gap to inherit it again. The first matching pattern wins.")
            Menu {
                Picker("Edit spacing for", selection: $target) {
                    Text("Display defaults").tag(GapTarget.everyDisplay)
                    Text("Built-in display").tag(GapTarget.builtIn)
                    ForEach(patterns.subtracting(["built-in"]).sorted(), id: \.self) { name in
                        Text(GapTarget.display(name).title).tag(GapTarget.display(name))
                    }
                }
                Divider()
                Button("Display overrides…") { showPatterns = true }
                if target != .everyDisplay {
                    Button("Use display defaults") {
                        model.doc.resetGaps(target)
                        target = .everyDisplay
                    }
                }
            } label: {
                Label(target.title, systemImage: target == .builtIn ? "laptopcomputer" : "display").lineLimit(1)
            }.frame(maxWidth: 195)
        }
        .sheet(isPresented: $showPatterns) { GapOverrides(model: model, target: $target) }
    }

    @ViewBuilder private var presets: some View {
        ForEach(SpacingPreset.all, id: \.title) { preset in
            let active = model.doc.matches(preset, target)
            Button { model.doc.apply(preset, target) } label: {
                HStack(spacing: 10) {
                    let gap = CGFloat(preset.betweenWindows) / 6 + 1
                    HStack(spacing: gap) {
                        RoundedRectangle(cornerRadius: 2)
                        VStack(spacing: gap) {
                            RoundedRectangle(cornerRadius: 2)
                            RoundedRectangle(cornerRadius: 2)
                        }
                    }
                    .padding(gap).frame(width: 43, height: 31)
                    .background(.foreground.opacity(0.12), in: .rect(cornerRadius: 5))
                    .foregroundStyle(active ? Color.accentColor : .secondary)
                    Text(preset.title).font(.callout.weight(.medium))
                    Spacer(minLength: 0)
                    if active { Image(systemName: "checkmark").font(.callout.bold()).foregroundStyle(.tint) }
                }
                .padding(.horizontal, 10).frame(minHeight: 44, maxHeight: 60)
                .background(.tint.opacity(active ? 0.09 : 0), in: .rect(cornerRadius: 9))
                .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(Color.accentColor.opacity(active ? 0.62 : 0)) }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
            .help("Between windows: \(border.effectiveGap(preset.betweenWindows)) pt · Sides & bottom: \(border.effectiveGap(preset.edges)) pt · Top: \(border.effectiveGap(preset.top)) pt")
        }
    }

    @ViewBuilder private var gaps: some View {
        HStack {
            Text("Window gaps").font(.headline)
            if border.isEnabled {
                Text("Minimum \(border.width) pt for the focus border").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                if model.doc.usesSeparateGaps(target) { confirmLink = true } else { separate.toggle() }
            } label: {
                Label(individual ? "Link values" : "Adjust separately", systemImage: individual ? "link" : "slider.horizontal.3")
            }
            .font(.callout).buttonStyle(.borderless)
            .confirmationDialog("Link gap values?", isPresented: $confirmLink, titleVisibility: .visible) {
                Button("Link values") { model.doc.linkGaps(target); separate = false }
            } message: {
                Text("Rows and columns will use \(model.doc.effectiveGapValue(.betweenWindows, target)) pt. Sides and bottom will use \(model.doc.effectiveGapValue(.edges, target)) pt. The top edge stays separate.")
            }
        }.frame(height: 32)
        if individual {
            Grid(horizontalSpacing: 20, verticalSpacing: 0) {
                GridRow { gapSlider(.side(.horizontal)); gapSlider(.side(.vertical)) }
                GridRow { gapSlider(.side(.left)); gapSlider(.side(.right)) }
                GridRow { gapSlider(.side(.bottom)); gapSlider(.side(.top)) }
            }
        } else {
            gapSlider(.betweenWindows)
            gapSlider(.edges)
            gapSlider(.top)
        }
    }

    private func gapSlider(_ kind: GapKind) -> some View {
        let minimum = min(32, max(0, border.width))
        return SettingSlider(
            title: kind.title, value: model.binding({ $0.effectiveGapValue(kind, target) }, { $0.setGapValue($1, kind, target) }),
            range: minimum ... 48, entryRange: minimum ... 500, labelWidth: individual ? 57 : 148,
            reset: model.doc.canResetGap(kind, target) ? { model.doc.setGapValue(nil, kind, target) } : nil,
            editing: { active in
                if active { highlighted = kind } else if highlighted == kind { highlighted = nil }
            },
        )
        .overlay(alignment: .bottom) { Divider().opacity(0.5) }
    }

    private var enabled: Binding<Bool> {
        model.binding({ $0.previewBorder.isEnabled }, { doc, isOn in
            if !isOn { lastWidth = doc.previewBorder.width }
            doc.set(["focused-border", "width"], isOn ? .int(Int64(lastWidth)) : nil)
        })
    }

    private var differentColor: Binding<Bool> {
        model.binding({ $0.previewBorder.floatingColor != nil }, { doc, isOn in
            let path = ["focused-border", "floating-color"]
            if !isOn, let hex = doc.get(path)?.asStringOrNil { lastColor = hex }
            doc.set(path, isOn ? .string(lastColor) : nil)
            floating = isOn
        })
    }

    @ViewBuilder private var borderPalette: some View {
        Text("Preview focus").font(.callout.weight(.medium)).foregroundStyle(.secondary)
        Picker("Preview focus", selection: $floating) {
            Text("Tiled").tag(false)
            Text("Floating").tag(true)
        }.pickerStyle(.segmented).labelsHidden()
        if border.isEnabled {
            let separateColor = floating && border.floatingColor != nil
            let title = separateColor ? "Floating color" : "Border color"
            let path = ["focused-border", separateColor ? "floating-color" : "color"]
            let fallback = FocusedBorderConfig().color
            let color = model.binding({ Color(($0.get(path)?.asStringOrNil).flatMap(RgbaColor.parse) ?? fallback) },
                                      { $0.set(path, .string($1.hexString)) })
            HStack {
                Text(title).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                SettingReset(title: title, action: separateColor || border.color != fallback ? { model.doc.set(path, nil) } : nil)
            }.padding(.top, 5)
            HStack(spacing: 7) {
                ForEach(["#88C0D0", "#3AEAA0", "#6AA7FF", "#9B82FF", "#F386AB", "#FFC265"], id: \.self) { hex in
                    Button { color.wrappedValue = Color(RgbaColor.parse(hex) ?? fallback) } label: {
                        Circle().fill(Color(RgbaColor.parse(hex) ?? fallback)).frame(width: 16, height: 16)
                            .overlay { Circle().strokeBorder(.primary.opacity(0.15), lineWidth: 0.5) }
                            .overlay { if color.wrappedValue.hexString == hex { Circle().stroke(lineWidth: 1.5).padding(-2) } }
                    }.buttonStyle(.plain).help(hex).accessibilityLabel(hex)
                }
                ColorPicker(title, selection: color).labelsHidden().controlSize(.small)
            }
        }
    }

    @ViewBuilder private var borderControls: some View {
        if border.isEnabled {
            let width = model.number(["focused-border", "width"], default: 0)
            let radius = model.number(["focused-border", "radius"], default: FocusedBorderConfig().radius)
            SettingSlider(title: "Thickness", value: width, range: 1 ... 32,
                          reset: border.width == 4 ? nil : { width.wrappedValue = 4 })
            Divider()
            SettingSlider(title: "Corner radius", value: radius, range: 0 ... 64,
                          reset: border.radius == FocusedBorderConfig().radius ? nil : { radius.wrappedValue = FocusedBorderConfig().radius })
            Divider()
            SettingSwitch(title: "Separate color for floating windows", isOn: differentColor)
        } else {
            Text("Turn on Show border to highlight the window you’re using.").foregroundStyle(.secondary)
        }
    }

    private var menuStyles: some View {
        ScrollView {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Spacer()
                    MenuBarLabel(color: .white).environmentObject(tray)
                    Image(systemName: "wifi")
                    Image(systemName: "battery.100percent")
                    Text(Date.now, style: .time).fixedSize()
                }
                .foregroundStyle(.white).padding(.horizontal, 16).frame(height: 36)
                .background(.black.opacity(0.25)).frame(height: 84, alignment: .top)
                .background(DesktopWallpaper()).clipShape(.rect(cornerRadius: 10)).padding(.vertical, 18)
                ForEach(MenuBarStyle.allCases) { style in
                    let selected = tray.experimentalUISettings.displayStyle == style
                    Button { tray.experimentalUISettings.displayStyle = style } label: {
                        HStack(spacing: 16) {
                            Text(style.title).fixedSize()
                            Spacer()
                            MenuBarLabel(style: style).environmentObject(TrayMenuModel.styleExamples)
                            Image(systemName: "checkmark").foregroundStyle(.tint).opacity(selected ? 1 : 0)
                        }.frame(height: 50).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                    Divider()
                }
            }
        }
    }
}

extension ConfigDocument {
    var previewBorder: FocusedBorderConfig {
        var border = FocusedBorderConfig()
        border.width = get(["focused-border", "width"])?.asIntOrNil ?? border.width
        border.radius = get(["focused-border", "radius"])?.asIntOrNil ?? border.radius
        border.color = (get(["focused-border", "color"])?.asStringOrNil).flatMap(RgbaColor.parse) ?? border.color
        border.floatingColor = (get(["focused-border", "floating-color"])?.asStringOrNil).flatMap(RgbaColor.parse)
        return border
    }
}

/// The ordered pattern editor also supports displays that aren't connected right now.
private struct GapOverrides: View {
    @ObservedObject var model: SettingsModel
    @Binding var target: GapTarget
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Display overrides").font(.title2.bold())
            Text("Use a display name, pattern, main, secondary or built-in. The first match for each gap wins.")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(GapSide.allCases, id: \.self) { side in
                        GapOverrideRows(model: model, side: side)
                    }
                }
            }
            HStack {
                Button(model.doc.hasBuiltInGaps ? "Remove built-in overrides" : "Customize built-in display") {
                    model.doc.setHasBuiltInGaps(!model.doc.hasBuiltInGaps)
                    target = model.doc.hasBuiltInGaps ? .builtIn : .everyDisplay
                }
                Spacer()
                Button("Done") {
                    if case .display(let p) = target, !model.doc.gapPatterns.contains(p) { target = .everyDisplay }
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 510, height: 435)
    }
}

private struct GapOverrideRows: View {
    @ObservedObject var model: SettingsModel
    let side: GapSide

    private var gap: Binding<GapDraft> {
        model.binding({ $0.gap(side.group, side.rawValue) }, { $0.setGap(side.group, side.rawValue, $1) })
    }

    var body: some View {
        HStack {
            Text(side.title).fontWeight(.medium)
            Spacer()
            Menu("Add display") {
                ForEach(["built-in", "main", "secondary"] + Set(model.displays.map(\.name)).subtracting(["built-in", "main", "secondary"]).sorted(), id: \.self) { name in
                    Button(name) { gap.wrappedValue.perMonitor.append(.init(pattern: name, value: gap.wrappedValue.defaultValue)) }
                        .disabled(gap.wrappedValue.perMonitor.contains { $0.pattern == name })
                }
            }.fixedSize()
        }.frame(height: 37)
        ForEach(gap.wrappedValue.perMonitor.indices, id: \.self) { i in
            let item = Binding<GapDraft.MonitorGap>(get: {
                gap.wrappedValue.perMonitor.getOrNil(atIndex: i) ?? .init(pattern: "", value: 0)
            }, set: { value in
                if gap.wrappedValue.perMonitor.indices.contains(i) { gap.wrappedValue.perMonitor[i] = value }
            })
            HStack {
                DisplayPatternField(pattern: item.pattern)
                TextField("Points", value: item.value, format: .number).labelsHidden().frame(width: 55)
                Text("pt").foregroundStyle(.secondary)
                Button { if i > 0 { gap.wrappedValue.perMonitor.swapAt(i, i - 1) } } label: { Image(systemName: "arrow.up") }
                    .disabled(i == 0).help("Match earlier")
                Button { gap.wrappedValue.perMonitor.remove(at: i) } label: { Image(systemName: "minus.circle") }
                    .help("Remove override")
            }.padding(.bottom, 7)
        }
        Divider()
    }
}

/// Clearing the text while replacing a pattern must not remove the override row.
private struct DisplayPatternField: View {
    @Binding var pattern: String
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Pattern", text: $text).labelsHidden().focused($focused)
            .onChange(of: pattern, initial: true) { _, value in text = value }
            .onChange(of: text) { _, value in if !value.isEmpty && value != pattern { pattern = value } }
            .onChange(of: focused) { _, active in if !active && text.isEmpty { text = pattern } }
    }
}
