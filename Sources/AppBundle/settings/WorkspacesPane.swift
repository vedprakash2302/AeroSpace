import AppKit
import Common
import SwiftUI

struct WorkspacesPane: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        SettingsPane(
            title: "Displays",
            subtitle: "Assign workspaces to displays or drag them across screens. Works even when an external display is unplugged.",
        ) {
            Section {
                DisplayCanvas(model: model)
                    .frame(height: 240)
                    .padding(.vertical, 6)
            } footer: {
                HStack(spacing: 14) {
                    Legend(systemImage: "pin.fill", text: "Pinned to display")
                    Legend(systemImage: "circle.fill", text: "Focused", color: .accentColor)
                    Legend(systemImage: "circle", text: "Visible")
                    Spacer()
                    Text("Click a workspace to switch · Drag to pin").foregroundStyle(.secondary)
                }
                .font(.caption)
            }

            if !model.workspaceNames.isEmpty {
                Section {
                    ForEach(model.workspaceNames, id: \.self) { ws in
                        WorkspaceDisplayRuleRow(model: model, workspace: ws)
                    }
                } header: {
                    Text("Workspace display rules")
                } footer: {
                    Text("Choose which display each workspace prefers when connected. Secondary falls back to your main display when undocked.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            Section {
                if model.desks.isEmpty {
                    Text("None yet. A desk layout is remembered automatically for each display setup.").foregroundStyle(.secondary)
                } else {
                    FlowLayout(spacing: 8) {
                        ForEach(model.desks, id: \.key) { desk in DeskPill(model: model, desk: desk) }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("Remembered desks")
            } footer: {
                Text("When you reconnect a display setup, workspaces and floating windows return where you left them. Explicit rules above take priority.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onAppear { model.refreshEnvironment() }
    }
}

private enum DisplayRuleChoice: Hashable {
    case automatic
    case main
    case secondary
    case custom(String)
}

private struct WorkspaceDisplayRuleRow: View {
    @ObservedObject var model: SettingsModel
    let workspace: String

    private var currentPatterns: [String] {
        model.doc.workspaceAssignments.first { $0.workspace == workspace }?.patterns ?? []
    }

    private var currentChoice: DisplayRuleChoice {
        guard let first = currentPatterns.first else { return .automatic }
        if first == "main" { return .main }
        if first == "secondary" { return .secondary }
        return .custom(currentPatterns.joined(separator: ", "))
    }

    private var info: WorkspaceInfo? {
        model.workspaces.first { $0.name == workspace }
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Text(workspace)
                    .font(.system(.callout, design: .rounded).weight(.bold))
                    .monospacedDigit()
                    .frame(minWidth: 22, minHeight: 22)
                    .padding(.horizontal, 4)
                    .foregroundStyle(info?.isFocused == true ? Color.white : .primary)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(info?.isFocused == true ? Color.accentColor : Color.primary.opacity(0.08)),
                    )
                if let appIds = info?.appIds, !appIds.isEmpty {
                    HStack(spacing: -3) {
                        ForEach(appIds.prefix(4), id: \.self) { appId in
                            Image(nsImage: model.icon(appId))
                                .resizable()
                                .interpolation(.high)
                                .frame(width: 17, height: 17)
                        }
                        if appIds.count > 4 {
                            Text("+\(appIds.count - 4)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.leading, 5)
                        }
                    }
                } else {
                    Text("Empty").font(.caption).foregroundStyle(.tertiary)
                }
            }
            Spacer()
            Picker("Display for workspace \(workspace)", selection: choiceBinding) {
                Text("Automatic").tag(DisplayRuleChoice.automatic)
                Text("Main display").tag(DisplayRuleChoice.main)
                Text("Secondary display").tag(DisplayRuleChoice.secondary)
                if case .custom(let label) = currentChoice {
                    Divider()
                    Text(label).tag(DisplayRuleChoice.custom(label))
                }
                let namedExtras = model.displays.filter { !$0.isMain && model.displays.count > 2 }
                if !namedExtras.isEmpty {
                    Divider()
                    ForEach(namedExtras) { display in
                        let pattern = "^" + NSRegularExpression.escapedPattern(for: display.name) + "$"
                        Text(display.name).tag(DisplayRuleChoice.custom("\(pattern), main"))
                    }
                }
            }
            .labelsHidden()
            .frame(width: 180)
        }
    }

    private var choiceBinding: Binding<DisplayRuleChoice> {
        Binding(
            get: { currentChoice },
            set: { choice in
                switch choice {
                    case .automatic: model.doc.setWorkspaceAssignment(workspace, [])
                    case .main: model.doc.setWorkspaceAssignment(workspace, ["main"])
                    case .secondary: model.doc.setWorkspaceAssignment(workspace, ["secondary", "main"])
                    case .custom(let raw):
                        let parts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                        model.doc.setWorkspaceAssignment(workspace, parts)
                }
            },
        )
    }
}

private struct Legend: View {
    let systemImage: String
    let text: String
    var color: Color = .secondary

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage).foregroundStyle(color).imageScale(.small)
            Text(text).foregroundStyle(.secondary)
        }
    }
}

private struct DeskPill: View {
    @ObservedObject var model: SettingsModel
    let desk: RememberedDesk
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            if desk.isCurrent { Circle().fill(.green).frame(width: 6.5, height: 6.5) }
            Image(systemName: desk.monitorNames.count > 1 ? "display.2" : "laptopcomputer")
                .foregroundStyle(.secondary)
            Text(desk.monitorNames.joined(separator: " + "))
            if isHovered {
                Button {
                    model.forget(desk: desk)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Forget this desk")
            }
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(desk.isCurrent ? Color.green.opacity(0.11) : Color.primary.opacity(0.06)))
        .overlay(Capsule().strokeBorder(desk.isCurrent ? Color.green.opacity(0.28) : Color.primary.opacity(0.08), lineWidth: 0.75))
        .onHover { hovering in withAnimation(.easeOut(duration: 0.12)) { isHovered = hovering } }
        .help(deskHelp)
        .contextMenu {
            Button("Forget This Desk") { model.forget(desk: desk) }
        }
    }

    private var deskHelp: String {
        let count = desk.floatingWindowCount
        let windows = "\(count) floating window position\(count == 1 ? "" : "s") remembered"
        return desk.isCurrent ? "Connected now. \(windows)" : windows
    }
}

/// The displays, drawn to scale and arranged like in System Settings, with the workspaces on each of them
private struct DisplayCanvas: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        GeometryReader { geometry in
            let displays = model.displays
            let bounds = displays.map(\.frame).reduce(CGRect.null) { $0.union($1) }
            if displays.isEmpty || bounds.isNull {
                Text("No displays").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let gap: CGFloat = 14
                let scale = min(
                    (geometry.size.width - gap * CGFloat(displays.count - 1)) / bounds.width,
                    (geometry.size.height - 24) / bounds.height,
                )
                let contentWidth = bounds.width * scale + gap * CGFloat(displays.count - 1)
                let offsetX = (geometry.size.width - contentWidth) / 2
                ZStack(alignment: .topLeading) {
                    ForEach(displays) { display in
                        let order = CGFloat(displays.firstIndex(of: display) ?? 0)
                        DisplayBox(model: model, display: display, workspaces: workspaces(on: display))
                            .frame(width: display.frame.width * scale, height: display.frame.height * scale + 20)
                            .offset(x: offsetX + (display.frame.minX - bounds.minX) * scale + order * gap, y: (display.frame.minY - bounds.minY) * scale)
                    }
                }
            }
        }
    }

    /// Workspaces shown on the display: the ones kept there, and the others that are there now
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
    @State private var isTargeted = false

    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(LinearGradient(
                        colors: [Color(red: 0.16, green: 0.19, blue: 0.25), Color(red: 0.22, green: 0.26, blue: 0.34)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing,
                    ))
                VStack(spacing: 0) {
                    Rectangle().fill(.white.opacity(0.18)).frame(height: 5)
                    ScrollView(showsIndicators: false) {
                        FlowLayout(spacing: 6) {
                            ForEach(workspaces, id: \.self) { name in
                                WorkspaceCard(model: model, name: name)
                            }
                        }
                        .padding(8)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(isTargeted ? Color.accentColor : Color.primary.opacity(0.22), lineWidth: isTargeted ? 2.5 : 1),
            )
            .scaleEffect(isTargeted ? 1.02 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.75), value: isTargeted)
            .dropDestination(for: String.self) { names, _ in
                guard let name = names.first else { return false }
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { model.keep(workspace: name, on: display) }
                return true
            } isTargeted: { isTargeted = $0 }
            HStack(spacing: 4) {
                if display.isMain { Image(systemName: "menubar.rectangle").imageScale(.small) }
                Text(display.name).lineLimit(1)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(height: 14)
        }
    }
}

private struct WorkspaceCard: View {
    @ObservedObject var model: SettingsModel
    let name: String
    @State private var isHovered = false

    var body: some View {
        let info = model.workspaces.first { $0.name == name }
        let isKept = model.keptDisplayId(name) != nil
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 3) {
                Text(name).font(.system(.callout, design: .rounded).weight(.bold)).lineLimit(1)
                Spacer(minLength: 0)
                if isKept { Image(systemName: "pin.fill").font(.system(size: 8)).foregroundStyle(.secondary) }
            }
            HStack(spacing: -3) {
                let appIds = info?.appIds ?? []
                ForEach(appIds.prefix(3), id: \.self) { appId in
                    Image(nsImage: model.icon(appId)).resizable().frame(width: 16, height: 16)
                }
                if appIds.count > 3 {
                    Text("+\(appIds.count - 3)").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).padding(.leading, 5)
                }
                if appIds.isEmpty { Text("Empty").font(.system(size: 9)).foregroundStyle(.tertiary) }
            }
            .frame(height: 16)
        }
        .padding(7)
        .frame(width: 70)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(.regularMaterial)
                .opacity(info == nil ? 0.65 : 1),
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(info?.isFocused == true ? Color.accentColor : info?.isVisible == true ? Color.white.opacity(0.7) : .clear, lineWidth: 1.8),
        )
        .shadow(color: .black.opacity(isHovered ? 0.28 : 0.14), radius: isHovered ? 4 : 2, y: 1)
        .scaleEffect(isHovered ? 1.03 : 1)
        .onHover { hovering in withAnimation(.easeOut(duration: 0.12)) { isHovered = hovering } }
        .draggable(name) {
            Text(name).font(.system(.title3, design: .rounded).weight(.bold)).padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(.regularMaterial))
        }
        .onTapGesture {
            Task.startUnstructured {
                await model.run("workspace \(name)")
                model.refreshEnvironment()
            }
        }
        .help(info?.isVisible == true ? "Workspace \(name), showing now" : "Workspace \(name). Click to show it")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Workspace \(name)\(isKept ? ", kept on this display" : "")")
        .accessibilityAddTraits(.isButton)
        .contextMenu {
            ForEach(model.displays) { other in
                Button("Pin to \(other.name)") { model.keep(workspace: name, on: other) }
            }
            Divider()
            Button("Automatic (Move Freely)") { model.doc.setWorkspaceAssignment(name, []) }
                .disabled(!isKept)
        }
    }
}

extension SettingsModel {
    /// The display the workspace is kept on, by the config
    func keptDisplayId(_ workspace: String) -> String? {
        guard let patterns = doc.workspaceAssignments.first(where: { $0.workspace == workspace })?.patterns else { return nil }
        let monitors = globalSortedMonitorInfos
        for pattern in patterns {
            guard case .success(let description) = parseMonitorDescription(pattern) else { continue }
            if let monitor = description.resolveMonitorInfo(sortedMonitors: monitors) { return monitor.displayId }
        }
        return nil
    }

    func keep(workspace: String, on display: DisplayInfo) {
        let patterns: [String] = if display.isMain {
            ["main"]
        } else if displays.count == 2 {
            ["secondary", "main"] // Falls back to the main display when there's only one
        } else {
            ["^" + NSRegularExpression.escapedPattern(for: display.name) + "$", "main"]
        }
        doc.setWorkspaceAssignment(workspace, patterns)
    }
}
