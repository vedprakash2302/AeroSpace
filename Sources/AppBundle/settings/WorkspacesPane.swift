import AppKit
import Common
import SwiftUI

enum DisplaysTab: String, CaseIterable {
    case workspaces = "Workspaces"
    case setups = "Saved setups"
}

struct WorkspacesPane: View {
    @ObservedObject var model: SettingsModel
    @State private var tab = DisplaysTab.workspaces
    @State private var selected: String?

    var body: some View {
        VStack(spacing: 0) {
            PaneHeaderBar("Displays") {
                SettingHelp(tab == .workspaces
                    ? "Select a workspace to inspect it. Drag it to another display to set its preference. A dot marks the focused workspace."
                    : "Aeroman remembers workspaces and floating windows for each display setup. Explicit workspace preferences take priority.")
            }
            PaneTabs(selection: $tab)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if tab == .workspaces {
                        DisplayCanvas(model: model, selected: $selected).frame(height: 208).padding(.top, 14)
                        if let name = selected, model.workspaceNames.contains(name) {
                            HStack {
                                Picker("Workspace", selection: $selected) {
                                    ForEach(model.workspaceNames, id: \.self) { ws in Text("Workspace \(ws)").tag(String?.some(ws)) }
                                }.labelsHidden().fixedSize()
                                Spacer()
                                Button("Switch to workspace") {
                                    Task.startUnstructured {
                                        await model.run("workspace \(name)")
                                        model.refreshEnvironment()
                                    }
                                }.disabled(model.workspaces.first { $0.isFocused }?.name == name)
                            }.padding(.vertical, 8)
                            WorkspaceDisplayRuleRow(model: model, workspace: name)
                        }
                        Button("Display spacing…") { model.appearanceTab = .spacing; model.section = .look }
                            .buttonStyle(.link).padding(.top, 10)
                    } else {
                        SettingHeading("Saved display setups")
                        if model.desks.isEmpty {
                            Text("Aeroman remembers each display setup automatically.").foregroundStyle(.secondary)
                        }
                        ForEach(model.desks, id: \.key) { desk in
                            HStack(spacing: 12) {
                                Image(systemName: desk.monitorNames.count > 1 ? "display.2" : "laptopcomputer")
                                RowLabel(title: desk.monitorNames.joined(separator: " + "),
                                         detail: "\(desk.floatingWindowCount) floating window positions saved")
                                Spacer()
                                if desk.isCurrent { Text("Connected").foregroundStyle(.secondary) }
                                Button("Forget", role: .destructive) { model.forget(desk: desk) }
                                    .help("Forget the saved positions for this display setup")
                            }.padding(.vertical, 12)
                            Divider()
                        }
                    }
                }.padding(.bottom, 14)
            }
        }
        .onAppear { model.refreshEnvironment() }
        .onChange(of: model.saveState) { _, state in if state == .saved { model.refreshEnvironment() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            model.refreshEnvironment()
        }
        .onChange(of: model.workspaceNames, initial: true) { _, names in
            if !names.contains(selected ?? "") { selected = model.workspaces.first(where: \.isFocused)?.name ?? names.first }
        }
    }
}

private struct WorkspaceDisplayRuleRow: View {
    @ObservedObject var model: SettingsModel
    let workspace: String

    private var patterns: [String] {
        model.doc.workspaceAssignments.first { $0.workspace == workspace }?.patterns ?? []
    }

    var body: some View {
        let current = model.workspaces.first { $0.name == workspace }?.displayId
        let display = model.displays.first { $0.id == current }
        let named = model.displays.filter { !$0.isMain && model.displays.count > 2 }
        let choices = [[], ["main"], ["secondary", "main"]] + named.map { model.assignment(for: $0) }
        SettingRow(title: "Preferred display", help: "Automatic follows your saved setup. A preferred display takes priority whenever it’s connected.",
                   reset: patterns.isEmpty ? nil : { model.doc.setWorkspaceAssignment(workspace, []) }) {
            Picker("Preferred display", selection: Binding(get: { patterns }, set: { model.doc.setWorkspaceAssignment(workspace, $0) })) {
                Text("Automatic").tag([String]())
                Text("Main display").tag(["main"])
                if model.displays.count <= 2 || patterns == ["secondary", "main"] {
                    Text("Secondary display").tag(["secondary", "main"])
                }
                ForEach(named) { monitor in Text(model.displayTitle(monitor)).tag(model.assignment(for: monitor)) }
                if !choices.contains(patterns) { Text(patterns.joined(separator: ", ")).tag(patterns) }
            }.labelsHidden().frame(width: 185)
        }
        HStack {
            Text("Currently on")
            Spacer()
            Text(display.map(model.displayTitle) ?? "Not active").foregroundStyle(.secondary)
        }.frame(height: 34)
        if patterns.first == "secondary" && model.displays.count != 2 && patterns.dropFirst().contains("main") {
            Text("Secondary display applies to a two-display setup. This workspace currently uses the main display.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

private struct DisplayCanvas: View {
    @ObservedObject var model: SettingsModel
    @Binding var selected: String?

    var body: some View {
        GeometryReader { geometry in
            let displays = model.displays
            let bounds = displays.map(\.frame).reduce(CGRect.null) { $0.union($1) }
            if displays.isEmpty || bounds.isNull {
                Text("No displays").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // Reserve the caption and gutter inside each screen's slot, including vertically stacked setups.
                let scale = min(geometry.size.width / bounds.width, geometry.size.height / bounds.height)
                let offsetX = (geometry.size.width - bounds.width * scale) / 2
                ZStack(alignment: .topLeading) {
                    ForEach(displays) { display in
                        DisplayBox(model: model, display: display, workspaces: workspaces(on: display), selected: $selected)
                            .padding(.horizontal, 5).padding(.bottom, 4)
                            .frame(width: display.frame.width * scale, height: display.frame.height * scale)
                            .offset(x: offsetX + (display.frame.minX - bounds.minX) * scale, y: (display.frame.minY - bounds.minY) * scale)
                    }
                }
            }
        }
    }

    private func workspaces(on display: DisplayInfo) -> [String] {
        model.workspaceNames.filter { name in
            let displayId = model.keptDisplayId(name) ?? model.workspaces.first { $0.name == name }?.displayId
                ?? model.displays.first(where: \.isMain)?.id
            return displayId == display.id
        }
    }
}

private struct DisplayBox: View {
    @ObservedObject var model: SettingsModel
    let display: DisplayInfo
    let workspaces: [String]
    @Binding var selected: String?
    @State private var isTargeted = false

    var body: some View {
        VStack(spacing: 6) {
            VStack(spacing: 0) {
                Rectangle().fill(.white.opacity(0.18)).frame(height: 6)
                ScrollView {
                    FlowLayout(spacing: 6) {
                        ForEach(workspaces, id: \.self) { name in
                            WorkspaceCard(model: model, name: name, selected: $selected)
                        }
                    }.padding(8)
                }
            }
            .background(DesktopWallpaper()).clipShape(.rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(isTargeted ? Color.accentColor : .primary.opacity(0.12), lineWidth: isTargeted ? 3 : 1) }
            .dropDestination(for: String.self) { names, _ in
                guard let name = names.first, model.workspaceNames.contains(name) else { return false }
                selected = name
                model.keep(workspace: name, on: display)
                return true
            } isTargeted: { isTargeted = $0 }
            Label(model.displayTitle(display), systemImage: display.isBuiltIn ? "laptopcomputer" : "display")
                .lineLimit(1).font(.caption).foregroundStyle(.secondary).frame(height: 14)
        }
    }
}

private struct WorkspaceCard: View {
    @ObservedObject var model: SettingsModel
    let name: String
    @Binding var selected: String?

    var body: some View {
        let info = model.workspaces.first { $0.name == name }
        let isKept = model.keptDisplayId(name) != nil
        let appIds = info?.appIds ?? []
        Button { selected = name } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 3) {
                    Text(name).font(.callout.bold()).lineLimit(1)
                    if info?.isFocused == true { Circle().fill(.white).frame(width: 5, height: 5) }
                    Spacer(minLength: 0)
                    if isKept { Image(systemName: "display").font(.system(size: 9)) }
                }
                HStack(spacing: -3) {
                    ForEach(appIds.prefix(3), id: \.self) { id in
                        Image(nsImage: model.icon(id)).resizable().frame(width: 16, height: 16)
                    }
                    if appIds.count > 3 { Text("+\(appIds.count - 3)").font(.caption2).padding(.leading, 5) }
                    if appIds.isEmpty { Text("Empty").font(.caption2).opacity(0.7) }
                }.frame(height: 16)
            }
            .padding(7).frame(width: 66).foregroundStyle(.white)
            .background(.black.opacity(selected == name ? 0.62 : 0.34), in: .rect(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(selected == name ? 1 : 0.24), lineWidth: 1.5) }
        }
        .buttonStyle(.plain).draggable(name)
        .help("Select workspace \(name) to inspect it. Drag to another display to assign it.")
        .accessibilityLabel("Workspace \(name)\(isKept ? ", assigned to this display" : "")")
        .accessibilityAddTraits(selected == name ? .isSelected : [])
        .contextMenu {
            ForEach(model.displays) { other in
                Button("Assign to \(model.displayTitle(other))") { model.keep(workspace: name, on: other) }
            }
            Divider()
            Button("Automatic") { model.doc.setWorkspaceAssignment(name, []) }
        }
    }
}

extension SettingsModel {
    func keptDisplayId(_ workspace: String) -> String? {
        guard let patterns = doc.workspaceAssignments.first(where: { $0.workspace == workspace })?.patterns else { return nil }
        let monitors = globalSortedMonitorInfos
        for pattern in patterns {
            guard case .success(let description) = parseMonitorDescription(pattern) else { continue }
            if let monitor = description.resolveMonitorInfo(sortedMonitors: monitors) { return monitor.displayId }
        }
        return nil
    }

    private func sequenceNumberIfSameName(_ display: DisplayInfo) -> Int? {
        guard displays.contains(where: { $0.name == display.name && $0.id != display.id }) else { return nil }
        return displays.firstIndex(of: display).map { $0 + 1 }
    }

    func displayTitle(_ display: DisplayInfo) -> String {
        guard let number = sequenceNumberIfSameName(display) else { return display.name }
        return "\(display.name) (\(number))"
    }

    func assignment(for display: DisplayInfo) -> [String] {
        if display.isMain { return ["main"] }
        if displays.count == 2 { return ["secondary", "main"] }
        if let number = sequenceNumberIfSameName(display) { return [String(number), "main"] }
        return ["^" + NSRegularExpression.escapedPattern(for: display.name) + "$", "main"]
    }

    func keep(workspace: String, on display: DisplayInfo) {
        doc.setWorkspaceAssignment(workspace, assignment(for: display))
    }
}
