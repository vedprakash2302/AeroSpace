import Common
import SwiftUI

enum AutomationTab: String, CaseIterable {
    case events = "Events"
    case rules = "Window rules"
}

enum AutomationEvent: String, CaseIterable, Identifiable {
    case startup = "after-startup-command"
    case focus = "on-focus-changed"
    case display = "on-focused-monitor-changed"
    case shortcuts = "on-mode-changed"

    var id: String { rawValue }
    var title: String {
        switch self {
            case .startup: "Aeroman starts"
            case .focus: "Window or workspace focus changes"
            case .display: "Focused display changes"
            case .shortcuts: "Shortcut set changes"
        }
    }
    var symbol: String {
        switch self {
            case .startup: "bolt"
            case .focus: "scope"
            case .display: "display"
            case .shortcuts: "command"
        }
    }
}

extension ConfigDocument {
    static let pointerToDisplay = "move-mouse monitor-lazy-center"

    var movesPointerToDisplay: Bool {
        get { commands([AutomationEvent.display.rawValue]).contains(Self.pointerToDisplay) }
        set {
            guard newValue != movesPointerToDisplay else { return }
            let path = [AutomationEvent.display.rawValue]
            var list = commands(path).filter { $0 != Self.pointerToDisplay && !$0.isEmpty }
            if newValue { list.append(Self.pointerToDisplay) }
            setCommands(path, list)
        }
    }
}

/// Shared picker for shortcuts, event actions and window rules. Only the custom editor needs raw commands.
struct ActionChooser: View {
    @ObservedObject var model: SettingsModel
    let title: String
    var excludesAppShortcuts = false
    let select: (String) -> Void
    @State private var showing = false
    @State private var query = ""

    private var choices: [(title: String, command: String)] {
        var options = commonCommands
        for direction in ["left", "right", "up", "down"] {
            for command in ["focus \(direction)", "move \(direction)", "join-with \(direction)"] {
                options.append((model.actionName(command), command))
            }
        }
        for name in model.workspaceNames where name != "1" {
            options.append(("Go to workspace \(name)", "workspace \(name)"))
            options.append(("Send the window to workspace \(name)", "move-node-to-workspace \(name)"))
        }
        for mode in model.doc.modeNames where mode != mainModeId { options.append(("Switch to \(mode) shortcuts", "mode \(mode)")) }
        let pads = model.doc.scratchpads
        let padApps = Set(pads.map(\.scratchpad.appId))
        let assigned = excludesAppShortcuts ? model.doc.bindings(mode: mainModeId) : []
        let assignedApps = Set(assigned.compactMap { focusAppQuery(of: $0.commands) }.map {
            model.doc.resolveApp(query: $0, knownApps: model.knownApps).appId
        })
        for (name, pad) in pads where !assignedApps.contains(pad.appId) {
            let command = "scratchpad \(name)"
            if assigned.contains(where: { $0.commands == [command] }) { continue }
            options.append(("Show or hide \(model.app(pad.appId).name)", command))
        }
        for app in model.knownApps where !padApps.contains(app.appId) && !assignedApps.contains(app.appId) {
            options.append(("Jump to \(app.name)", formatFocusAppCommand(appId: app.appId)))
        }
        return options.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.command.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        Button { query = ""; showing = true } label: { Label(title, systemImage: "plus") }
            .popover(isPresented: $showing) {
                VStack(alignment: .leading, spacing: 9) {
                    SettingsFilter(prompt: "Find an action or app", text: $query)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(choices, id: \.command) { choice in
                                Button {
                                    showing = false
                                    select(choice.command)
                                } label: {
                                    Text(choice.title).frame(maxWidth: .infinity, minHeight: 30, alignment: .leading).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                Divider().opacity(0.45)
                            }
                        }
                    }
                    Divider()
                    Button { showing = false; select("") } label: { Label("Custom command…", systemImage: "terminal") }
                        .buttonStyle(.link)
                }.padding(14).frame(width: 325, height: 370)
            }
    }
}

struct AutomationsPane: View {
    @ObservedObject var model: SettingsModel
    @State private var editor: AutomationDraft?

    private var active: [AutomationEvent] {
        AutomationEvent.allCases.filter { model.doc.commands([$0.rawValue]).contains { !$0.isEmpty } }
    }

    var body: some View {
        VStack(spacing: 0) {
            PaneHeaderBar("Automations") {
                if model.automationTab == .events {
                    SettingHelp("Choose when to run an action. Actions for the same event run from top to bottom. Use the arrows to reorder them.")
                    Button { editor = AutomationDraft() } label: { Label("New automation", systemImage: "plus") }
                } else {
                    SettingHelp("Window rules run from top to bottom. The first match stops the list unless it continues. Pop-up apps use their app settings instead.")
                }
            }
            PaneTabs(selection: $model.automationTab)
            if model.automationTab == .rules {
                WindowRulesView(model: model)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        SettingHeading("Configured events")
                        if active.isEmpty {
                            Text("Choose an event and an action to get started.").foregroundStyle(.secondary).padding(.vertical, 10)
                        }
                        ForEach(active) { event in eventRow(event) }
                        if !active.contains(.startup) || !active.contains(.focus) {
                            SettingHeading("Start from an example")
                            if !active.contains(.startup) { example(.startup, "workspace 1") }
                            if !active.contains(.focus) { example(.focus, "move-mouse window-lazy-center") }
                        }
                    }.padding(.bottom, 18)
                }
            }
        }
        .onAppear { model.refreshEnvironment() }
        .sheet(item: $editor) { AutomationEditor(model: model, draft: $0) }
    }

    private func eventRow(_ event: AutomationEvent) -> some View {
        let list = model.doc.commands([event.rawValue])
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(event.title, systemImage: event.symbol).fontWeight(.medium)
                Spacer()
                SettingReset(title: event.title, action: { model.doc.setCommands([event.rawValue], []) })
                Button { editor = AutomationDraft(event: event) } label: { Image(systemName: "plus") }.help("Add an action")
            }
            ForEach(list.indices, id: \.self) { index in
                HStack(spacing: 8) {
                    Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
                    Button(model.actionName(list[index])) { editor = AutomationDraft(event: event, index: index, command: list[index]) }
                        .buttonStyle(.plain).lineLimit(2).help("Edit action")
                    if event == .display && list[index] == ConfigDocument.pointerToDisplay {
                        Button("Layout & Focus ↗") { model.layoutTab = .focus; model.section = .layout }.buttonStyle(.link)
                            .help("Center the pointer only when it’s on another display. This is also a setting in Layout & Focus.")
                    }
                    Spacer()
                    if list.count > 1 {
                        ForEach([-1, 1], id: \.self) { delta in
                            Button {
                                var reordered = list
                                reordered.swapAt(index, index + delta)
                                model.doc.setCommands([event.rawValue], reordered)
                            } label: { Image(systemName: delta < 0 ? "arrow.up" : "arrow.down") }
                                .disabled(!list.indices.contains(index + delta)).help(delta < 0 ? "Run earlier" : "Run later")
                        }
                    }
                    Button { editor = AutomationDraft(event: event, index: index, command: list[index]) } label: { Image(systemName: "pencil") }
                        .help("Edit action")
                }.font(.callout).padding(.leading, 20)
            }
            Divider().padding(.top, 6)
        }.buttonStyle(.borderless).padding(.top, 6)
    }

    private func example(_ event: AutomationEvent, _ command: String) -> some View {
        Button { editor = AutomationDraft(event: event, command: command) } label: {
            HStack(spacing: 12) {
                Image(systemName: event.symbol).foregroundStyle(.secondary).frame(width: 22)
                RowLabel(title: model.actionName(command), detail: event == .startup ? "When Aeroman starts" : "When window or workspace focus changes")
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary).font(.caption)
            }.padding(.vertical, 10).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct AutomationDraft: Identifiable {
    let id = UUID()
    var event: AutomationEvent = .startup
    var index: Int? = nil
    var command = ""

    func write(to doc: inout ConfigDocument, remove: Bool = false) {
        var actions = doc.commands([event.rawValue])
        if let index {
            guard actions.indices.contains(index) else { return }
            if remove { actions.remove(at: index) } else { actions[index] = command }
        } else {
            if actions == [""] { actions = [] }
            actions.append(command)
        }
        doc.setCommands([event.rawValue], actions)
    }
}

private struct AutomationEditor: View {
    @ObservedObject var model: SettingsModel
    @State var draft: AutomationDraft
    @State private var custom = false
    @Environment(\.dismiss) private var dismiss

    private var duplicate: Bool {
        let actions = model.doc.commands([draft.event.rawValue])
        return draft.event == .display && draft.command == ConfigDocument.pointerToDisplay &&
            actions.indices.contains { $0 != draft.index && actions[$0] == draft.command }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(draft.index == nil ? "New automation" : "Edit action").font(.title2.bold())
            Picker("When", selection: $draft.event) {
                ForEach(AutomationEvent.allCases) { event in Text(event.title).tag(event) }
            }.disabled(draft.index != nil)
            HStack {
                Text("Do").foregroundStyle(.secondary)
                if !custom && !draft.command.isEmpty { Text(model.actionName(draft.command)).lineLimit(2) }
                Spacer()
                ActionChooser(model: model, title: draft.command.isEmpty ? "Choose action" : "Change") { command in
                    draft.command = command
                    custom = command.isEmpty
                }
            }
            if custom { CommandField(command: $draft.command) }
            else if !draft.command.isEmpty { Button("Edit as command…") { custom = true }.buttonStyle(.link) }
            if duplicate { Text("Already enabled in Layout & Focus.").foregroundStyle(.secondary) }
            Divider()
            HStack {
                if draft.index != nil {
                    Button("Remove", role: .destructive) { draft.write(to: &model.doc, remove: true); dismiss() }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(draft.index == nil ? "Add action" : "Done") { draft.write(to: &model.doc); dismiss() }
                    .disabled(duplicate || draft.command.trimmingCharacters(in: .whitespaces).isEmpty || commandProblem(draft.command) != nil)
                    .keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 440)
    }
}
