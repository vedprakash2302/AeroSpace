import AppKit
import Common
import HotKey
import SwiftUI

struct ShortcutsPane: View {
    @ObservedObject var model: SettingsModel
    @State private var mode = mainModeId
    @State private var search = ""
    @State private var newShortcut: NewShortcut? = nil

    var body: some View {
        let rows = filteredRows
        SettingsPane(title: "Shortcuts", subtitle: "Click a shortcut to change it. They work in every app.") {
            Section {
                HStack(spacing: 10) {
                    if model.doc.modeNames.count > 1 {
                        Picker("Shortcut set", selection: $mode) {
                            ForEach(model.doc.modeNames, id: \.self) { Text(modeTitle($0)).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                    Spacer()
                    TextField("Search", text: $search, prompt: Text("Search shortcuts"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 220)
                    addMenu
                }
                if mode != mainModeId {
                    Text("These shortcuts work after a shortcut switches to “\(mode)”. Most of them switch back afterwards.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if rows.isEmpty {
                Section {
                    Text(search.isEmpty ? "No shortcuts yet" : "No shortcuts match “\(search)”").foregroundStyle(.secondary)
                }
            }
            ForEach(ShortcutMeaning.Group.allCases, id: \.self) { group in
                let groupRows = rows.filter { $0.group == group }
                if !groupRows.isEmpty {
                    Section(group.title) {
                        ForEach(groupRows) { row in ShortcutRowView(model: model, mode: mode, row: row) }
                    }
                }
            }
        }
        .onChangeCompat(of: model.doc.modeNames) { if !$0.contains(mode) { mode = mainModeId } }
        .sheet(item: $newShortcut) { NewShortcutSheet(model: model, mode: mode, shortcut: $0) }
    }

    private var filteredRows: [ShortcutRow] {
        let rows = shortcutRows(model.doc.bindings(mode: mode))
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        if query.isEmpty { return rows }
        return rows.filter { row in
            row.title.lowercased().contains(query) ||
                row.bindings.contains { $0.key.contains(query) || prettyKey($0.key).lowercased().contains(query) || $0.commands.joined().contains(query) }
        }
    }

    private var addMenu: some View {
        Menu {
            Button("Show the Window Panel") { newShortcut = NewShortcut(title: "Show the window panel", commands: ["window-panel"]) }
            Button("Float or Tile the Window") { newShortcut = NewShortcut(title: "Float or tile the window", commands: ["layout floating tiling"]) }
            Button("Keep the Window on Every Workspace") { newShortcut = NewShortcut(title: "Keep the window on every workspace", commands: ["sticky"]) }
            Button("Fill the Screen") { newShortcut = NewShortcut(title: "Fill the screen", commands: ["fullscreen"]) }
            Button("Reload the Config") { newShortcut = NewShortcut(title: "Reload the config", commands: ["reload-config"]) }
            let pads = model.doc.scratchpads.filter { model.doc.scratchpadKey($0.name) == nil }
            if !pads.isEmpty {
                Divider()
                ForEach(pads, id: \.name) { pad in
                    Button("Show or Hide \(model.app(pad.scratchpad.appId).name)") {
                        newShortcut = NewShortcut(title: "Show or hide \(model.app(pad.scratchpad.appId).name)", commands: ["scratchpad \(pad.name)"])
                    }
                }
            }
            Divider()
            Button("Custom…") { newShortcut = NewShortcut(title: "Custom shortcut", commands: [""]) }
        } label: {
            Label("Add Shortcut", systemImage: "plus")
        }
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private func modeTitle(_ mode: String) -> String {
        mode == mainModeId ? "Normal" : mode.prefix(1).uppercased() + mode.dropFirst()
    }
}

private struct ShortcutRowView: View {
    @ObservedObject var model: SettingsModel
    let mode: String
    let row: ShortcutRow
    @State private var showEditor = false
    @State private var problem: String? = nil

    var body: some View {
        HStack(spacing: 10) {
            if let appId = scratchpadAppId {
                Image(nsImage: model.icon(appId)).resizable().frame(width: 20, height: 20)
            }
            VStack(alignment: .leading, spacing: 2) {
                if row.isCustom {
                    Text(row.title).font(.system(.callout, design: .monospaced)).lineLimit(2)
                } else {
                    Text(title)
                }
                if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
            }
            Spacer()
            if row.bindings.count == 1 && !row.isCustom {
                let binding = row.bindings[0]
                KeyRecorder(model: model, notation: binding.key) { problem = rename(binding.key, to: $0) }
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
            Button("Remove Shortcut\(row.bindings.count == 1 ? "" : "s")", role: .destructive) {
                for binding in row.bindings { model.doc.removeBinding(mode: mode, key: binding.key) }
            }
        }
    }

    private var title: String {
        guard let pad = scratchpadName else { return row.title }
        return "Show or hide \(model.app(model.doc.scratchpads.first { $0.name == pad }?.scratchpad.appId ?? pad).name)"
    }

    private var scratchpadName: String? {
        row.id.hasPrefix("scratchpad ") ? String(row.id.dropFirst("scratchpad ".count)) : nil
    }

    private var scratchpadAppId: String? {
        scratchpadName.flatMap { name in model.doc.scratchpads.first { $0.name == name }?.scratchpad.appId }
    }

    private func rename(_ key: String, to newKey: String) -> String? {
        renameBinding(model, mode: mode, from: key, to: newKey)
    }
}

/// Returns a problem, if any
@MainActor private func renameBinding(_ model: SettingsModel, mode: String, from key: String, to newKey: String) -> String? {
    if key == newKey { return nil }
    if let existing = model.doc.bindings(mode: mode).first(where: { $0.key == newKey }) {
        let what = shortcutMeaning(existing.commands)?.title ?? existing.commands.joined(separator: ", ")
        return "\(prettyKey(newKey)) is already used to \(what.prefix(1).lowercased() + what.dropFirst())"
    }
    model.doc.renameBinding(mode: mode, from: key, to: newKey)
    return nil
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
    @State private var problem: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(row.isCustom ? "Custom shortcut" : row.title).font(.headline)
            ForEach(currentBindings, id: \.key) { binding in
                HStack {
                    Text(shortcutMeaning(binding.commands)?.title ?? binding.commands.joined(separator: ", "))
                        .lineLimit(1)
                    Spacer()
                    KeyRecorder(model: model, notation: binding.key) { problem = renameBinding(model, mode: mode, from: binding.key, to: $0) }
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
            if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    LabeledContent(shortcut.title) {
                        KeyRecorder(model: model, notation: key, startRecording: true) { key = $0 }
                    }
                    if let existing = model.doc.bindings(mode: mode).first(where: { $0.key == key }) {
                        Text("Already used for: \(shortcutMeaning(existing.commands)?.title ?? existing.commands.joined(separator: ", "))")
                            .foregroundStyle(.red).font(.callout)
                    }
                }
                if shortcut.commands == [""] {
                    Section("Commands, run in order") {
                        CommandListEditor(commands: $commands)
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    model.doc.setBinding(mode: mode, key: key, commands: commands)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(key.isEmpty || commands.allSatisfy(\.isEmpty) || model.doc.bindings(mode: mode).contains { $0.key == key })
            }
            .padding()
        }
        .frame(width: 520, height: shortcut.commands == [""] ? 400 : 220)
        .onAppear { commands = shortcut.commands }
    }
}
