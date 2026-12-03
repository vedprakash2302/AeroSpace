import AppKit
import Common
import ServiceManagement
import SwiftUI

struct GeneralPane: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        let defaults = Config()
        SettingsPane(title: "General", subtitle: "How Aeroman starts, how it arranges windows, and its updates.") {
            UpdatesSection()
            Section {
                Toggle("Start Aeroman when you log in", isOn: model.boolBinding("start-at-login", default: defaults.startAtLogin))
                if let problem = model.loginItemProblem {
                    LabeledContent {
                        Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                    } label: {
                        Text(problem).font(.callout).foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: model.boolBinding("auto-reload-config", default: defaults.autoReloadConfig)) {
                    RowLabel(title: "Apply edits to the config file right away", detail: "When you change the file in a text editor")
                }
            }
            Section("Windows") {
                Picker("Default workspace layout", selection: stringBinding("default-root-container-layout", default: "tiles")) {
                    Text("Tiles (side by side)").tag("tiles")
                    Text("Accordion (stacked)").tag("accordion")
                }
                Picker("Split direction", selection: stringBinding("default-root-container-orientation", default: "auto")) {
                    Text("Automatic").tag("auto")
                    Text("Left to right").tag("horizontal")
                    Text("Top to bottom").tag("vertical")
                }
                Toggle(isOn: model.binding({ $0.isCallsFollowEnabled }, { $0.setCallsFollowEnabled($1) })) {
                    RowLabel(
                        title: "Pin meeting & call windows across workspaces",
                        detail: "Keeps active Teams and Zoom call windows floating on whichever workspace you switch to",
                    )
                }
                Toggle(isOn: model.boolBinding("automatically-unhide-macos-hidden-apps", default: defaults.automaticallyUnhideMacosHiddenApps)) {
                    RowLabel(
                        title: "Keep normal apps visible after ⌘H",
                        detail: "Immediately unhides normal apps if hidden with ⌘H. Pop-up overlays still hide normally.",
                    )
                }
            }
            Section("Mouse and keyboard") {
                Toggle("Focus follows the mouse", isOn: model.binding(
                    { $0.get(["focus-follows-mouse", "enabled"])?.asBoolOrNil ?? false },
                    { $0.set(["focus-follows-mouse", "enabled"], $1 ? .bool(true) : nil) },
                ))
                Toggle(isOn: mouseFollowsFocus) {
                    RowLabel(title: "Move the mouse to the focused display", detail: "When focus moves to another display")
                }
                Picker("Keyboard layout of shortcuts", selection: model.binding(
                    { $0.get(["key-mapping", "preset"])?.asStringOrNil ?? "qwerty" },
                    { $0.set(["key-mapping", "preset"], $1 == "qwerty" ? nil : .string($1)) },
                )) {
                    ForEach(KeyMapping.Preset.allCases, id: \.rawValue) { Text($0.rawValue.capitalized).tag($0.rawValue) }
                }
            }
            Section {
                LabeledContent("File") {
                    Button {
                        model.revealConfigFile()
                    } label: {
                        Text(model.fileUrl.path.replacing(FileManager.default.homeDirectoryForCurrentUser.path, with: "~"))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.link)
                    .help("Show in Finder")
                }
                HStack {
                    Button("Edit Config File…") { model.isShowingConfigEditor = true }
                    Spacer()
                    Menu("Restore Previous Version") {
                        let backups = model.backups
                        if backups.isEmpty { Text("No backups yet. One is made before your first change") }
                        ForEach(backups.prefix(20), id: \.self) { url in
                            Button(backupTitle(url)) { model.restoreBackup(url) }
                        }
                    }
                    .fixedSize()
                    .help("Go back to how the config was. You can undo this too")
                }
            } header: {
                Text("Config file")
            } footer: {
                Text("Settings saves your changes in this file as you make them. Comments in it aren't kept.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                DisclosureGroup("Advanced") {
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
                    Toggle("Alternate the direction of nested containers", isOn: model.boolBinding(
                        "enable-normalization-opposite-orientation-for-nested-containers",
                        default: defaults.enableNormalizationOppositeOrientationForNestedContainers,
                    ))
                    LabeledContent("Config version") {
                        HStack {
                            Text(String(model.doc.int("config-version") ?? 1)).foregroundStyle(.secondary)
                            if model.doc.isConfigVersionOutdated {
                                Button("Update to \(ConfigVersion.max.rawValue)") { model.doc.updateConfigVersion() }
                                    .help("Keeps how Aeroman behaves. Workspaces that your shortcuts switch to stay around when empty")
                            }
                        }
                    }
                    LabeledContent("Commands after Aeroman starts") {
                        CommandListEditor(commands: commandsBinding("after-startup-command"), emptyText: "None")
                    }
                    LabeledContent("When focus changes") {
                        CommandListEditor(commands: commandsBinding("on-focus-changed"), emptyText: "Nothing")
                    }
                    LabeledContent("When the focused display changes") {
                        CommandListEditor(commands: commandsBinding("on-focused-monitor-changed"), emptyText: "Nothing")
                    }
                    LabeledContent("When the shortcut set changes") {
                        CommandListEditor(commands: commandsBinding("on-mode-changed"), emptyText: "Nothing")
                    }
                }
            }
        }
    }

    private static let mouseCommand = "move-mouse monitor-lazy-center"

    private var mouseFollowsFocus: Binding<Bool> {
        model.binding(
            { $0.commands(["on-focused-monitor-changed"]).contains(Self.mouseCommand) },
            { doc, isOn in
                var commands = doc.commands(["on-focused-monitor-changed"]).filter { $0 != Self.mouseCommand }
                if isOn { commands.append(Self.mouseCommand) }
                doc.setCommands(["on-focused-monitor-changed"], commands)
            },
        )
    }

    private func commandsBinding(_ key: String) -> Binding<[String]> {
        model.binding({ $0.commands([key]) }, { $0.setCommands([key], $1) })
    }

    private func stringBinding(_ key: String, default defaultValue: String) -> Binding<String> {
        model.binding({ $0.string(key) ?? defaultValue }, { $0.set([key], .string($1)) })
    }

    /// `aerospace-2026-12-01T23-30-51.123.toml` -> `Today at 23:30`
    private func backupTitle(_ url: URL) -> String {
        let stamp = url.deletingPathExtension().lastPathComponent.replacing("aerospace-", with: "")
        let parser = DateFormatter()
        parser.dateFormat = "yyyy-MM-dd'T'HH-mm-ss.SSS"
        guard let date = parser.date(from: String(stamp.prefix(23))) else { return stamp }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: date)
    }
}
