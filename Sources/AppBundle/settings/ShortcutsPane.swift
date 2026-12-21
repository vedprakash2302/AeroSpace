import AppKit
import Common
import HotKey
import SwiftUI

struct ShortcutsPane: View {
    @ObservedObject var model: SettingsModel
    @State private var mode = mainModeId
    @State private var search = ""
    @State private var recordedKey: String?
    @State private var newShortcut: NewShortcut? = nil
    @State private var showAppPicker = false
    @State private var pendingApp: AppIdentity? = nil
    @State private var collapsed: Set<ShortcutMeaning.Group> = []
    @State private var showKeyboard = false

    var body: some View {
        let rows = filteredRows
        let appItems = filteredAppShortcuts
        let groups: [ShortcutMeaning.Group] = mode == mainModeId
            ? [.moveAround, .arrange, .other]
            : ShortcutMeaning.Group.allCases

        VStack(spacing: 0) {
            PaneHeaderBar("Shortcuts") {
                Button { showKeyboard = true } label: { Label("Keyboard layout", systemImage: "keyboard") }
                    .popover(isPresented: $showKeyboard) { keyboardSettings }
                ActionChooser(model: model, title: "Add shortcut", excludesAppShortcuts: mode == mainModeId) { command in
                    newShortcut = NewShortcut(title: command.isEmpty ? "Custom shortcut" : model.actionName(command), commands: [command])
                }
            }
            VStack(spacing: 8) {
                HStack(spacing: 10) {
                    SettingsFilter(prompt: "Find an action, app or shortcut", text: Binding(
                        get: { search }, set: { recordedKey = nil; search = $0 },
                    ))
                    KeyRecorder(model: model, notation: "", placeholder: "Find by key") { key in
                        recordedKey = key
                        search = prettyKey(key)
                    }
                    if model.doc.modeNames.count > 1 {
                        Picker("Shortcut set", selection: $mode) {
                            ForEach(model.doc.modeNames, id: \.self) { Text(modeTitle($0)).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    SettingHelp("Choose Find by key and press a shortcut to locate it in this set. Click a key to change it. If another app takes the shortcut, use the slider icon while recording.")
                }
                if mode != mainModeId {
                    Text("These shortcuts work after a shortcut switches to “\(mode)”. Most of them switch back afterwards.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }.padding(.bottom, 10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    let visibleGroups = groups.filter { group in rows.contains { $0.group == group } }
                    ForEach(visibleGroups, id: \.self) { group in
                        category(group) {
                            ForEach(rows.filter { $0.group == group }) { row in
                                ShortcutRowView(model: model, mode: mode, row: row).frame(minHeight: 40)
                                Divider().opacity(0.55)
                            }
                        }
                    }
                    if mode == mainModeId && (search.isEmpty || !appItems.isEmpty || pendingApp != nil) {
                        category(.apps) { appShortcuts(appItems) }
                    } else if visibleGroups.isEmpty {
                        Text(search.isEmpty ? "No shortcuts yet" : "No shortcuts match “\(search)”").foregroundStyle(.secondary).padding(.vertical, 24)
                    }
                }.padding(.bottom, 18)
            }.id(mode + search)
        }
        .onAppear { model.refreshEnvironment() }
        .onChange(of: model.doc.modeNames) { _, modeNames in if !modeNames.contains(mode) { mode = mainModeId } }
        .sheet(item: $newShortcut) { NewShortcutSheet(model: model, mode: mode, shortcut: $0) }
    }

    @ViewBuilder private func appShortcuts(_ appItems: [AppShortcutItem]) -> some View {
        if appItems.isEmpty && pendingApp == nil {
            Text("Assign keys like ⌃⌥⌘A to jump straight to an app.").foregroundStyle(.secondary)
        }
        ForEach(appItems) { item in
            AppShortcutRowView(model: model, item: item).frame(minHeight: 47)
            Divider().opacity(0.55)
        }
        if let pending = pendingApp {
            PendingAppShortcutRow(model: model, app: pending, onDone: { pendingApp = nil }, onCancel: { pendingApp = nil })
        }
        HStack {
            Button { showAppPicker = true } label: { Label("Add app shortcut…", systemImage: "plus.circle") }
                .buttonStyle(.borderless)
                .popover(isPresented: $showAppPicker, arrowEdge: .bottom) {
                    AppPicker(model: model, excluded: Set(allAppShortcuts.map(\.app.appId))) { picked in
                        showAppPicker = false
                        search = ""
                        recordedKey = nil
                        pendingApp = picked
                    }
                }
            Spacer()
        }.padding(.top, 10)
    }

    private var allAppShortcuts: [AppShortcutItem] {
        var items: [AppShortcutItem] = []
        for binding in model.doc.bindings(mode: mainModeId) {
            if let query = focusAppQuery(of: binding.commands) {
                let app = model.doc.resolveApp(query: query, knownApps: model.knownApps)
                items.append(AppShortcutItem(id: "focus:\(binding.key)", app: app, binding: binding, isPopup: false))
            } else if let meaning = shortcutMeaning(binding.commands), meaning.family.hasPrefix("scratchpad ") {
                let padName = String(meaning.family.dropFirst("scratchpad ".count))
                let appId = model.doc.scratchpads.first { $0.name == padName }?.scratchpad.appId ?? padName
                let app = model.app(appId)
                items.append(AppShortcutItem(id: "pad:\(binding.key)", app: app, binding: binding, isPopup: true))
            }
        }
        return items.sorted { $0.app.name.localizedCaseInsensitiveCompare($1.app.name) == .orderedAscending }
    }

    private var filteredAppShortcuts: [AppShortcutItem] {
        guard mode == mainModeId else { return [] }
        if let recordedKey {
            let match = model.doc.bindingConflict(for: recordedKey)
            return allAppShortcuts.filter { $0.binding == match }
        }
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        if query.isEmpty { return allAppShortcuts }
        return allAppShortcuts.filter { item in
            item.app.name.lowercased().contains(query) ||
                item.app.appId.lowercased().contains(query) ||
                item.binding.key.lowercased().contains(query) ||
                prettyKey(item.binding.key).lowercased().contains(query) ||
                (item.isPopup && "pop-up scratchpad overlay".contains(query))
        }
    }

    private var filteredRows: [ShortcutRow] {
        if let recordedKey {
            guard let binding = model.doc.bindingConflict(for: recordedKey, mode: mode) else { return [] }
            return shortcutRows([binding])
        }
        let rows = shortcutRows(model.doc.bindings(mode: mode))
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        if query.isEmpty { return rows }
        return rows.filter { row in
            row.title.lowercased().contains(query) ||
                row.bindings.contains { $0.key.lowercased().contains(query) || prettyKey($0.key).lowercased().contains(query) || $0.commands.joined().lowercased().contains(query) }
        }
    }

    private func category(_ group: ShortcutMeaning.Group, @ViewBuilder content: () -> some View) -> some View {
        let expanded = !search.isEmpty || !collapsed.contains(group)
        return VStack(spacing: 0) {
            Button {
                if expanded { collapsed.insert(group) } else { collapsed.remove(group) }
            } label: {
                HStack {
                    Text(group.title).font(.callout.weight(.semibold))
                    Spacer()
                    if search.isEmpty { Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption) }
                }.foregroundStyle(.secondary).frame(height: 36).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(!search.isEmpty)
            if expanded { content() }
        }.padding(.top, 7)
    }

    private var keyboardSettings: some View {
        let preset = model.option(["key-mapping", "preset"], default: "qwerty")
        return SettingRow(title: "Keyboard layout", help: "Choose how Aeroman maps letter keys when reading and recording shortcuts.",
                          reset: preset.wrappedValue == "qwerty" ? nil : { preset.wrappedValue = "qwerty" }) {
            Picker("Keyboard layout", selection: preset) {
                ForEach(KeyMapping.Preset.allCases, id: \.rawValue) { Text($0.rawValue.capitalized).tag($0.rawValue) }
            }.labelsHidden().fixedSize()
        }.padding(14).frame(width: 340)
    }

    private func modeTitle(_ mode: String) -> String {
        mode == mainModeId ? "Normal" : mode.prefix(1).uppercased() + mode.dropFirst()
    }
}

private struct AppShortcutItem: Identifiable {
    let id: String
    let app: AppIdentity
    let binding: KeyBindingDraft
    let isPopup: Bool
}

private struct AppShortcutRowView: View {
    @ObservedObject var model: SettingsModel
    let item: AppShortcutItem

    var body: some View {
        let behavior = model.doc.behavior(of: item.app)
        HStack(spacing: 10) {
            Image(nsImage: model.icon(item.app.appId))
                .resizable()
                .interpolation(.high)
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(item.app.name).font(.body.weight(.medium)).lineLimit(1)
                    if item.isPopup {
                        Text("Pop-up")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.teal)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.teal.opacity(0.14)))
                    }
                }
                Text(subtitle(behavior: behavior))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            KeyRecorder(
                model: model,
                notation: item.binding.key,
                onClear: { model.doc.removeBinding(mode: mainModeId, key: item.binding.key) },
                conflictDescription: { candidate in
                    guard let existing = model.doc.bindingConflict(for: candidate, ignoringKey: item.binding.key) else { return nil }
                    return model.describeBinding(existing)
                },
            ) { recorded in
                model.doc.replaceAndRenameBinding(mode: mainModeId, from: item.binding.key, to: recorded)
            }
        }
        .contextMenu {
            Button("Show in Apps") {
                model.highlightedAppId = item.app.appId
                model.section = .apps
            }
            Divider()
            Button("Remove shortcut", role: .destructive) {
                model.doc.removeBinding(mode: mainModeId, key: item.binding.key)
            }
        }
    }

    private func subtitle(behavior: AppBehavior) -> String {
        if item.isPopup { return "Show or hide on the current workspace" }
        if behavior.placement == .pin { return "Pin · visible on every workspace" }
        if let ws = behavior.workspace { return "Workspace \(ws) · launches if closed" }
        return "Launches if closed"
    }
}

private struct PendingAppShortcutRow: View {
    @ObservedObject var model: SettingsModel
    let app: AppIdentity
    let onDone: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: model.icon(app.appId))
                .resizable()
                .interpolation(.high)
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(app.name).font(.body.weight(.medium))
                Text("Press a shortcut to jump to \(app.name)")
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
            }
            Spacer()
            KeyRecorder(
                model: model,
                notation: "",
                startRecording: true,
                placeholder: "+ Shortcut",
                conflictDescription: { candidate in
                    guard let existing = model.doc.bindingConflict(for: candidate) else { return nil }
                    return model.describeBinding(existing)
                },
            ) { recorded in
                _ = model.doc.setAppShortcutKey(recorded, for: app, replaceConflict: true)
                onDone()
            }
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Cancel")
        }
    }
}

private struct ShortcutRowView: View {
    @ObservedObject var model: SettingsModel
    let mode: String
    let row: ShortcutRow
    @State private var showEditor = false

    var body: some View {
        HStack(spacing: 10) {
            if let app = resolvedApp {
                Image(nsImage: model.icon(app.appId)).resizable().frame(width: 20, height: 20)
            }
            if row.isCustom {
                Text(row.bindings[0].commands.map(model.actionName).joined(separator: " → ")).lineLimit(2)
            } else {
                Text(displayTitle)
            }
            Spacer()
            if row.bindings.count == 1 && !row.isCustom {
                let binding = row.bindings[0]
                KeyRecorder(
                    model: model,
                    notation: binding.key,
                    onClear: { model.doc.removeBinding(mode: mode, key: binding.key) },
                    mode: mode,
                    conflictDescription: { candidate in
                        guard let existing = model.doc.bindingConflict(for: candidate, mode: mode, ignoringKey: binding.key) else { return nil }
                        return model.describeBinding(existing)
                    },
                ) { newKey in
                    model.doc.replaceAndRenameBinding(mode: mode, from: binding.key, to: newKey)
                }
            } else {
                Button {
                    showEditor = true
                } label: {
                    KeysSummary(row: row).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Click to change")
                .popover(isPresented: $showEditor, arrowEdge: .trailing) {
                    ShortcutEditor(model: model, mode: mode, row: row)
                }
            }
        }
        .contextMenu {
            Button("Remove shortcut\(row.bindings.count == 1 ? "" : "s")", role: .destructive) {
                for binding in row.bindings { model.doc.removeBinding(mode: mode, key: binding.key) }
            }
        }
    }

    private var displayTitle: String {
        if let pad = scratchpadName {
            let appId = model.doc.scratchpads.first { $0.name == pad }?.scratchpad.appId ?? pad
            return "Pop-up \(model.app(appId).name)"
        }
        if let query = focusAppRowQuery {
            return "Jump to \(model.doc.resolveApp(query: query, knownApps: model.knownApps).name)"
        }
        return row.title
    }

    private var scratchpadName: String? {
        row.id.hasPrefix("scratchpad ") ? String(row.id.dropFirst("scratchpad ".count)) : nil
    }

    private var focusAppRowQuery: String? {
        row.id.hasPrefix("focus-app ") ? String(row.id.dropFirst("focus-app ".count)) : nil
    }

    private var resolvedApp: AppIdentity? {
        if let pad = scratchpadName, let appId = model.doc.scratchpads.first(where: { $0.name == pad })?.scratchpad.appId {
            return model.app(appId)
        }
        if let query = focusAppRowQuery {
            return model.doc.resolveApp(query: query, knownApps: model.knownApps)
        }
        return nil
    }
}

/// The keys of a family of shortcuts, e.g. ⌥ H J K L, or ⌥ 1 … 5
private struct KeysSummary: View {
    let row: ShortcutRow

    var body: some View {
        HStack(spacing: 3) {
            if let modifiers = row.sharedModifiers {
                let keys = row.bindings.map { splitNotation($0.key).key }
                ForEach(Array(keycapLabels(modifiers.isEmpty ? "x" : modifiers + "-x").dropLast().enumerated()), id: \.offset) { _, label in
                    Keycap(label: label)
                }
                if keys.count > 4 && keys.allSatisfy({ Int($0) != nil }) {
                    Keycap(label: keyLabel(keys.first!))
                    Text("…").foregroundStyle(.secondary)
                    Keycap(label: keyLabel(keys.last!))
                } else {
                    ForEach(Array(keys.enumerated()), id: \.offset) { _, key in Keycap(label: keyLabel(key)) }
                }
            } else {
                ForEach(Array(row.bindings.prefix(3).enumerated()), id: \.offset) { index, binding in
                    if index > 0 { Text(",").foregroundStyle(.secondary) }
                    Keycaps(notation: binding.key)
                }
                if row.bindings.count > 3 { Text("…").foregroundStyle(.secondary) }
            }
            Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary).padding(.leading, 4)
        }
        .padding(.vertical, 2)
    }
}

/// Changes the keys of a family of shortcuts one by one, or the commands of a custom shortcut
private struct ShortcutEditor: View {
    @ObservedObject var model: SettingsModel
    let mode: String
    let row: ShortcutRow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(row.isCustom ? "Custom shortcut" : row.title).font(.headline)
            ForEach(currentBindings, id: \.key) { binding in
                HStack {
                    Text(model.describeBinding(binding))
                        .lineLimit(1)
                    Spacer()
                    KeyRecorder(
                        model: model,
                        notation: binding.key,
                        mode: mode,
                        conflictDescription: { candidate in
                            guard let existing = model.doc.bindingConflict(for: candidate, mode: mode, ignoringKey: binding.key) else { return nil }
                            return model.describeBinding(existing)
                        },
                    ) { newKey in
                        model.doc.replaceAndRenameBinding(mode: mode, from: binding.key, to: newKey)
                    }
                    Button {
                        model.doc.removeBinding(mode: mode, key: binding.key)
                    } label: {
                        Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Remove this shortcut")
                }
                if row.isCustom {
                    CommandListEditor(commands: model.binding(
                        { $0.bindings(mode: mode).first { $0.key == binding.key }?.commands ?? [] },
                        { $0.setBinding(mode: mode, key: binding.key, commands: $1) },
                    ))
                }
            }
        }
        .padding(16)
        .frame(width: row.isCustom ? 460 : 380)
    }

    /// The row's bindings as they are now. Keys change while the editor is open
    private var currentBindings: [KeyBindingDraft] {
        let commands = row.bindings.map(\.commands)
        return model.doc.bindings(mode: mode).filter { commands.contains($0.commands) }
            .sorted { (shortcutMeaning($0.commands)?.order ?? 0, $0.key) < (shortcutMeaning($1.commands)?.order ?? 0, $1.key) }
    }
}

struct NewShortcut: Identifiable {
    let id = UUID()
    let title: String
    let commands: [String]
}

private struct NewShortcutSheet: View {
    @ObservedObject var model: SettingsModel
    let mode: String
    let shortcut: NewShortcut
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var commands: [String] = []
    @State private var recordID = 0

    var body: some View {
        let conflict = model.doc.bindingConflict(for: key, mode: mode)
        VStack(alignment: .leading, spacing: 14) {
            Text("New shortcut").font(.title2.bold())
            HStack {
                Text(shortcut.title)
                Spacer()
                KeyRecorder(model: model, notation: key, startRecording: true) { key = $0 }.id(recordID)
            }
            if let conflict {
                Text("Already used for: \(model.describeBinding(conflict))").font(.callout)
                DisclosureGroup("Show existing assignment") { AssignmentDetails(model: model, key: key, mode: mode) }
            }
            if shortcut.commands == [""] {
                Text("Actions run in order").font(.callout).foregroundStyle(.secondary)
                ScrollView { CommandListEditor(commands: $commands) }.frame(height: 175)
            }
            Divider()
            HStack {
                if conflict != nil {
                    Button("Choose another") { key = ""; recordID += 1 }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(conflict == nil ? "Add" : "Replace") {
                    if let conflict { model.doc.removeBinding(mode: mode, key: conflict.key) }
                    model.doc.setBinding(mode: mode, key: key, commands: commands)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(key.isEmpty || commands.isEmpty || commands.contains { $0.trimmingCharacters(in: .whitespaces).isEmpty || commandProblem($0) != nil })
            }
        }
        .padding(20).frame(width: 500)
        .onAppear { commands = shortcut.commands }
    }
}
