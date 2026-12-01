import AppKit
import Common
import SwiftUI

struct AppearanceSection: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        SectionPage(
            title: "Border & Gaps",
            subtitle: "Changes here show up right away, so you can see them on your windows. Save to keep them.",
        ) {
            Section("Focused window border") {
                Toggle("Show a border around the focused window", isOn: borderEnabled)
                if borderEnabled.wrappedValue {
                    LabeledContent("Width") {
                        HStack {
                            Slider(value: intBinding(["focused-border", "width"], default: 0, removeAt: nil), in: 1 ... 16, step: 1)
                            Text("\(model.doc.get(["focused-border", "width"])?.asIntOrNil ?? 0) pt").monospacedDigit().frame(width: 44)
                        }
                    }
                    LabeledContent("Corner radius") {
                        HStack {
                            Slider(value: intBinding(["focused-border", "radius"], default: 10, removeAt: 10), in: 0 ... 30, step: 1)
                            Text("\(model.doc.get(["focused-border", "radius"])?.asIntOrNil ?? 10) pt").monospacedDigit().frame(width: 44)
                        }
                    }
                    ColorPicker("Color", selection: colorBinding(["focused-border", "color"], fallback: FocusedBorderConfig().color))
                    Toggle("Different color for floating windows", isOn: floatingColorEnabled)
                    if floatingColorEnabled.wrappedValue {
                        ColorPicker("Floating window color", selection: colorBinding(
                            ["focused-border", "floating-color"],
                            fallback: FocusedBorderConfig().color,
                        ))
                    }
                    Text("The border is hidden while you drag windows, and for macOS fullscreen windows.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                GapRow(model: model, title: "Between windows, horizontally", group: "inner", side: "horizontal")
                GapRow(model: model, title: "Between windows, vertically", group: "inner", side: "vertical")
                GapRow(model: model, title: "Screen edge, left", group: "outer", side: "left")
                GapRow(model: model, title: "Screen edge, right", group: "outer", side: "right")
                GapRow(model: model, title: "Screen edge, top", group: "outer", side: "top")
                GapRow(model: model, title: "Screen edge, bottom", group: "outer", side: "bottom")
            } header: {
                Text("Gaps")
            } footer: {
                Text("A gap can differ per monitor, e.g. smaller on the built-in display. The first matching monitor pattern wins.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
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

private struct GapRow: View {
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
                if !gap.wrappedValue.perMonitor.isEmpty { Text("Other monitors").foregroundStyle(.secondary).font(.caption) }
                NumberField(value: gap.defaultValue)
                Menu {
                    ForEach(["built-in", "main", "secondary"] + model.monitorNames, id: \.self) { pattern in
                        Button(pattern) { gap.wrappedValue.perMonitor.append(.init(pattern: pattern, value: gap.wrappedValue.defaultValue)) }
                    }
                } label: {
                    Image(systemName: "display")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Use a different value on a particular monitor")
            }
            ForEach(gap.wrappedValue.perMonitor.indices, id: \.self) { index in
                HStack {
                    Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
                    TextField("Monitor pattern", text: Binding(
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

struct GeneralSection: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        let defaults = Config()
        SectionPage(title: "General", subtitle: "Startup, layout defaults and callbacks.") {
            Section("Startup") {
                Toggle("Start AeroSpace at login", isOn: model.boolBinding("start-at-login", default: defaults.startAtLogin))
                Toggle("Reload the config automatically when the file changes", isOn: model.boolBinding("auto-reload-config", default: defaults.autoReloadConfig))
                Picker("Config version", selection: model.binding(
                    { $0.int("config-version") ?? 1 },
                    { $0.set(["config-version"], .int(Int64($1))) },
                )) {
                    ForEach(ConfigVersion.allCases, id: \.rawValue) { Text(String($0.rawValue)).tag($0.rawValue) }
                }
                LabeledContent("Commands after AeroSpace starts") {
                    CommandListEditor(commands: commandsBinding("after-startup-command"), emptyText: "None")
                }
            }
            Section("Layout") {
                Picker("Layout of new workspaces", selection: stringBinding("default-root-container-layout", default: "tiles")) {
                    Text("Tiles").tag("tiles")
                    Text("Accordion").tag("accordion")
                }
                Picker("Orientation of new workspaces", selection: stringBinding("default-root-container-orientation", default: "auto")) {
                    Text("Automatic (wide monitors horizontal)").tag("auto")
                    Text("Horizontal").tag("horizontal")
                    Text("Vertical").tag("vertical")
                }
                LabeledContent("Accordion padding") {
                    NumberField(value: model.binding(
                        { $0.int("accordion-padding") ?? defaults.accordionPadding },
                        { $0.set(["accordion-padding"], .int(Int64($1))) },
                    ))
                }
                Toggle("Flatten containers that have a single child", isOn: model.boolBinding(
                    "enable-normalization-flatten-containers",
                    default: defaults.enableNormalizationFlattenContainers,
                ))
                Toggle("Alternate orientation of nested containers", isOn: model.boolBinding(
                    "enable-normalization-opposite-orientation-for-nested-containers",
                    default: defaults.enableNormalizationOppositeOrientationForNestedContainers,
                ))
                Toggle("Unhide apps hidden with cmd-H automatically", isOn: model.boolBinding(
                    "automatically-unhide-macos-hidden-apps",
                    default: defaults.automaticallyUnhideMacosHiddenApps,
                ))
            }
            Section("Mouse") {
                Toggle("Focus follows mouse", isOn: model.binding(
                    { $0.get(["focus-follows-mouse", "enabled"])?.asBoolOrNil ?? false },
                    { $0.set(["focus-follows-mouse", "enabled"], $1 ? .bool(true) : nil) },
                ))
            }
            Section {
                LabeledContent("When focus changes") {
                    CommandListEditor(commands: commandsBinding("on-focus-changed"), emptyText: "Nothing")
                }
                LabeledContent("When the focused monitor changes") {
                    CommandListEditor(commands: commandsBinding("on-focused-monitor-changed"), emptyText: "Nothing")
                }
                LabeledContent("When the binding mode changes") {
                    CommandListEditor(commands: commandsBinding("on-mode-changed"), emptyText: "Nothing")
                }
            } header: {
                Text("Callbacks")
            } footer: {
                Text("For example 'move-mouse monitor-lazy-center' keeps the mouse on the focused monitor.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Picker("Keyboard layout of key bindings", selection: model.binding(
                    { $0.get(["key-mapping", "preset"])?.asStringOrNil ?? "qwerty" },
                    { $0.set(["key-mapping", "preset"], $1 == "qwerty" ? nil : .string($1)) },
                )) {
                    ForEach(KeyMapping.Preset.allCases, id: \.rawValue) { Text($0.rawValue).tag($0.rawValue) }
                }
            } header: {
                Text("Keyboard")
            } footer: {
                Text("Settings that aren't shown here can be edited in Raw TOML.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func commandsBinding(_ key: String) -> Binding<[String]> {
        model.binding({ $0.commands([key]) }, { $0.setCommands([key], $1) })
    }

    private func stringBinding(_ key: String, default defaultValue: String) -> Binding<String> {
        model.binding({ $0.string(key) ?? defaultValue }, { $0.set([key], .string($1)) })
    }
}
