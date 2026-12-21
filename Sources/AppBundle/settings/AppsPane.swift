import AppKit
import Common
import SwiftUI

private let placementColumnWidth: CGFloat = 76

private enum AppsFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case shortcuts = "Shortcuts"
    case tiled = "Tile"
    case floating = "Float"
    case pinned = "Pin"
    case popup = "Pop-up"

    var id: String { rawValue }
}

struct AppsPane: View {
    @ObservedObject var model: SettingsModel
    /// Apps added with +, kept visible until configured
    @State private var addedAppIds: [String] = []
    @State private var filter: AppsFilter = .all
    @State private var search = ""
    @State private var showAppPicker = false
    @State private var showDefaults = false
    @State private var exceptionsApp: AppIdentity? = nil

    private var allApps: [AppIdentity] {
        var result = model.doc.configuredApps(knownApps: model.knownApps)
        for appId in addedAppIds where !result.contains(where: { $0.appId == appId }) {
            result.append(model.app(appId))
        }
        if let highlighted = model.highlightedAppId, !result.contains(where: { $0.appId == highlighted }) {
            result.append(model.app(highlighted))
        }
        return result.sorted { lhs, rhs in
            let lHasKey = model.doc.appShortcutKey(for: lhs) != nil
            let rHasKey = model.doc.appShortcutKey(for: rhs) != nil
            if lHasKey != rHasKey { return lHasKey }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private var filteredApps: [AppIdentity] {
        let query = search.trimmingCharacters(in: .whitespaces)
        return allApps.filter { app in
            let behavior = model.doc.behavior(of: app)
            let placement = behavior.placement
            let matchesFilter: Bool = switch filter {
                case .all: true
                case .shortcuts: model.doc.appShortcutKey(for: app) != nil
                case .tiled: placement == .tile
                case .floating: placement == .float
                case .pinned: placement == .pin
                case .popup: placement == .popup
            }
            if !matchesFilter { return false }
            if query.isEmpty { return true }
            let key = model.doc.appShortcutKey(for: app) ?? ""
            let workspace = behavior.workspace.map { "Workspace \($0)" } ?? ""
            return [app.name, app.appId, placement.title, workspace, key, prettyKey(key)].contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    /// Pinned and Pop-up only once some app is
    private var visibleFilters: [AppsFilter] {
        let placements = Set(allApps.map { model.doc.behavior(of: $0).placement })
        return AppsFilter.allCases.filter { filter in
            switch filter {
                case .pinned: placements.contains(.pin) || self.filter == .pinned
                case .popup: placements.contains(.popup) || self.filter == .popup
                default: true
            }
        }
    }

    var body: some View {
        let apps = filteredApps
        VStack(spacing: 0) {
            PaneHeaderBar("Apps") {
                Button("Window rules") { model.automationTab = .rules; model.section = .automations }
                    .buttonStyle(.link)
                Button {
                    showAppPicker = true
                } label: {
                    Label("Add app", systemImage: "plus")
                }
                .popover(isPresented: $showAppPicker, arrowEdge: .bottom) {
                    AppPicker(model: model, excluded: Set(allApps.map(\.appId))) { picked in
                        showAppPicker = false
                        if !addedAppIds.contains(picked.appId) { addedAppIds.append(picked.appId) }
                        filter = .all
                        search = ""
                        model.highlightedAppId = picked.appId
                    }
                }
            }

            filterToolbar.padding(.bottom, 12)
            tableHeader
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    if apps.isEmpty { emptyState } else { appsTable(apps) }
                }
                .onChange(of: model.highlightedAppId, initial: true) { _, target in
                    guard let target else { return }
                    filter = .all
                    search = ""
                    withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(target, anchor: .center) }
                }
            }
        }
        .onAppear {
            model.refreshEnvironment()
        }
        .sheet(item: $exceptionsApp) { app in ExceptionsSheet(model: model, app: app) }
    }

    private var filterToolbar: some View {
        HStack(spacing: 10) {
            SettingsFilter(prompt: "Filter apps, placements or shortcuts", text: $search)
            Picker("Filter", selection: $filter) {
                ForEach(visibleFilters) { tab in Text(tab.rawValue).tag(tab) }
            }.labelsHidden().fixedSize()
            Button { showDefaults = true } label: { Label("Defaults", systemImage: "slider.horizontal.3") }
                .popover(isPresented: $showDefaults) { AppDefaults(model: model) }
        }
    }

    private var tableHeader: some View {
        HStack(spacing: 8) {
            Text("App").frame(maxWidth: .infinity, alignment: .leading)
            Text("Placement").frame(width: placementColumnWidth, alignment: .leading)
            Text("Details").frame(width: 102, alignment: .leading)
            Text("Shortcut").frame(width: 127, alignment: .trailing)
            Color.clear.frame(width: 20, height: 1)
        }
        .font(.callout.weight(.medium)).foregroundStyle(.secondary)
        .padding(.horizontal, 6).padding(.vertical, 8)
    }

    private func appsTable(_ apps: [AppIdentity]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(apps.enumerated()), id: \.element.appId) { index, app in
                AppRow(
                    model: model,
                    app: app,
                    isHighlighted: model.highlightedAppId == app.appId,
                    onOpenExceptions: { exceptionsApp = app },
                    onReset: {
                        model.doc.resetApp(app, knownApps: model.knownApps)
                        addedAppIds.removeAll { $0 == app.appId }
                        if model.highlightedAppId == app.appId { model.highlightedAppId = nil }
                    },
                )
                .id(app.appId)
                if index < apps.count - 1 {
                    Divider().opacity(0.45).padding(.leading, 50)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tertiary)
            Text(search.isEmpty ? "No apps in this view" : "No apps match “\(search)”")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            if filter == .shortcuts {
                Text("Choose All, then add a shortcut beside an app.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.025)),
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75),
        )
    }
}

private struct AppRow: View {
    @ObservedObject var model: SettingsModel
    let app: AppIdentity
    let isHighlighted: Bool
    let onOpenExceptions: () -> Void
    let onReset: () -> Void

    @State private var isHovered = false
    @State private var inspecting = false

    var body: some View {
        let behavior = model.doc.behavior(of: app)
        let shortcut = model.doc.appShortcutKey(for: app) ?? ""

        HStack(spacing: 8) {
            Button { inspecting = true } label: {
                HStack(spacing: 8) {
                    Image(nsImage: model.icon(app.appId))
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 28, height: 28)
                        .opacity(isInstalled ? 1 : 0.55)
                    Text(app.name).fontWeight(.medium).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help("\(app.name) · \(app.appId) · \(statusLine(behavior: behavior, hasShortcut: !shortcut.isEmpty))")

            Menu {
                Picker("Placement", selection: placementBinding) {
                    ForEach(Placement.allCases) { Label($0.title, systemImage: $0.systemImage).tag($0) }
                }
            } label: {
                Text(behavior.placement.title)
            }
            .menuStyle(.borderlessButton).fixedSize()
            .frame(width: placementColumnWidth, alignment: .leading)
            .help(behavior.placement.help)

            whereControl(behavior: behavior)
                .frame(width: 102, alignment: .leading)

            KeyRecorder(
                model: model,
                notation: shortcut,
                placeholder: "+ Shortcut",
                onClear: { _ = model.doc.setAppShortcutKey(nil, for: app) },
                conflictDescription: { candidate in
                    guard let existing = model.doc.bindingConflict(for: candidate, ignoringKey: shortcut.isEmpty ? nil : shortcut) else {
                        return nil
                    }
                    return model.describeBinding(existing)
                },
            ) { recorded in
                _ = model.doc.setAppShortcutKey(recorded, for: app, replaceConflict: true)
            }
            .frame(width: 127, alignment: .trailing)

            Button { inspecting = true } label: {
                Image(systemName: "chevron.right").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    .frame(width: 20, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Configure \(app.name)")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 9)
        .background(rowBackground)
        .onHover { isHovered = $0 }
        .popover(isPresented: $inspecting) { inspector(behavior) }
    }

    private func inspector(_ behavior: AppBehavior) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(nsImage: model.icon(app.appId)).resizable().frame(width: 32, height: 32)
                RowLabel(title: app.name, detail: statusLine(behavior: behavior, hasShortcut: model.doc.appShortcutKey(for: app) != nil))
                Spacer()
                Button("Done") { inspecting = false }
            }.padding(.bottom, 14)
            HStack {
                Picker("Placement", selection: placementBinding) {
                    ForEach(Placement.allCases) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented).labelsHidden()
                SettingReset(title: "placement", action: model.doc.canResetPlacement(app, knownApps: model.knownApps) ? {
                    model.doc.resetPlacement(app, knownApps: model.knownApps)
                } : nil)
            }
            Text(behavior.placement.help).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true).padding(.vertical, 10)
            if let name = model.doc.scratchpadName(appId: app.appId) {
                PopupSizeSettings(model: model, scratchpadName: name)
            } else {
                if behavior.placement != .pin {
                    SettingRow(title: "Opens on", reset: behavior.workspace == nil ? nil : { model.doc.setWorkspace(nil, of: app, knownApps: model.knownApps) }) {
                        whereControl(behavior: behavior)
                    }
                }
                if behavior.placement == .tile {
                    SettingSwitch(title: "Tile extra windows", isOn: model.binding(
                        { $0.behavior(of: app).otherWindowsTile }, { $0.setOtherWindowsTile($1, of: app) },
                    ), help: "Tile additional windows of this app instead of floating them.")
                }
                Button("Title exceptions (\(model.doc.exceptionIndices(app).count))…") {
                    inspecting = false
                    onOpenExceptions()
                }.buttonStyle(.link).padding(.vertical, 12)
                if let shared = model.doc.sharedRuleName(app, knownApps: model.knownApps) {
                    Text("Shared rule: \(shared)").font(.caption).foregroundStyle(.secondary)
                }
            }
            AppShortcutRow(model: model, app: app, isPopup: behavior.placement == .popup).padding(.vertical, 10)
            Divider()
            Button("Reset app settings", role: .destructive) { inspecting = false; onReset() }
                .disabled(!model.doc.hasOwnSettings(app, knownApps: model.knownApps)).padding(.top, 12)
        }.padding(18).frame(width: 405)
    }

    private var rowBackground: Color {
        if isHighlighted { return Color.accentColor.opacity(0.09) }
        if isHovered { return Color.primary.opacity(0.025) }
        return .clear
    }

    @ViewBuilder
    private func whereControl(behavior: AppBehavior) -> some View {
        switch behavior.placement {
            case .popup:
                if let name = model.doc.scratchpadName(appId: app.appId),
                   let pad = model.doc.scratchpads.first(where: { $0.name == name })?.scratchpad
                {
                    Button("\(pad.widthPercent) × \(pad.heightPercent)%") { inspecting = true }
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        .buttonStyle(.plain).help("Adjust pop-up size")
                }
            case .pin:
                Label("Everywhere", systemImage: "pin.fill")
                    .font(.callout).foregroundStyle(.secondary)
                    .help("Opens where you are and stays visible on every workspace of its display")
            case .tile, .float:
                Menu {
                    Button {
                        model.doc.setWorkspace(nil, of: app, knownApps: model.knownApps)
                    } label: {
                        menuCheck("Current workspace", checked: behavior.workspace == nil)
                    }
                    Divider()
                    ForEach(model.workspaceNames, id: \.self) { ws in
                        Button {
                            model.doc.setWorkspace(ws, of: app, knownApps: model.knownApps)
                        } label: {
                            menuCheck("Workspace \(ws)", checked: behavior.workspace == ws)
                        }
                    }
                } label: {
                    Text(behavior.workspace.map { "Workspace \($0)" } ?? "Current").font(.callout).lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.visible)
                .controlSize(.small)
                .frame(maxWidth: 102)
                .help("Workspace where \(app.name) opens")
        }
    }

    @ViewBuilder
    private func menuCheck(_ label: String, checked: Bool) -> some View {
        if checked {
            Label(label, systemImage: "checkmark")
        } else {
            Text(label)
        }
    }

    private var isInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.appId) != nil
    }

    private var placementBinding: Binding<Placement> {
        model.binding({ $0.behavior(of: app).placement }, { $0.setPlacement($1, of: app, knownApps: model.knownApps) })
    }

    private func statusLine(behavior: AppBehavior, hasShortcut: Bool) -> String {
        if behavior.placement == .popup {
            return "Pop-up · hides on click away"
        }
        let count = model.windowCounts[app.appId] ?? 0
        var parts: [String] = []
        if count > 0 {
            parts.append("\(count) window\(count == 1 ? "" : "s")")
        } else if model.runningAppIds.contains(app.appId) {
            parts.append("Running")
        } else if !isInstalled {
            parts.append("Not installed")
        } else if hasShortcut {
            parts.append("Launches on shortcut")
        } else {
            parts.append("Not running")
        }
        if behavior.layout == .tile && behavior.otherWindowsTile {
            parts.append("extra windows tile")
        }
        return parts.joined(separator: " · ")
    }
}

private struct PopupSizeSettings: View {
    @ObservedObject var model: SettingsModel
    let scratchpadName: String

    var body: some View {
        dimension("Width", \.widthPercent)
        dimension("Height", \.heightPercent)
    }

    private func dimension(_ title: String, _ keyPath: WritableKeyPath<Scratchpad, Int>) -> some View {
        let defaultValue = Scratchpad()[keyPath: keyPath]
        let binding = model.binding(
            { $0.scratchpads.first { $0.name == scratchpadName }?.scratchpad[keyPath: keyPath] ?? defaultValue },
            { doc, value in
                guard var pad = doc.scratchpads.first(where: { $0.name == scratchpadName })?.scratchpad else { return }
                forgetChosenScratchpadSize(scratchpadName)
                pad[keyPath: keyPath] = value
                doc.setScratchpad(scratchpadName, pad)
            },
        )
        return SettingSlider(title: title, value: binding, range: 10 ... 100, unit: "%", labelWidth: 56,
                             reset: binding.wrappedValue == defaultValue ? nil : { binding.wrappedValue = defaultValue })
    }
}

private struct AppDefaults: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("App defaults").font(.headline).padding(.bottom, 10)
            SettingRow(title: "Unlisted apps", reset: model.doc.everyOtherAppFloats ? { model.doc.setEveryOtherAppFloats(false) } : nil) {
                Picker("Unlisted apps", selection: model.binding({ $0.everyOtherAppFloats }, { $0.setEveryOtherAppFloats($1) })) {
                    Text("Tile").tag(false)
                    Text("Float").tag(true)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            SettingSwitch(title: "Pin meeting and call windows", isOn: model.binding(
                { $0.isCallsFollowEnabled }, { $0.setCallsFollowEnabled($1) },
            ), defaultValue: true, help: "Keep calls visible across workspaces. Applies to Teams and Zoom by default.")
        }.padding(18).frame(width: 365)
    }
}

/// Picks an installed or running app (Running apps pinned first)
struct AppPicker: View {
    @ObservedObject var model: SettingsModel
    let excluded: Set<String>
    let onPick: (AppIdentity) -> Void
    @State private var search = ""

    var body: some View {
        VStack(spacing: 0) {
            TextField("Search apps", text: $search)
                .textFieldStyle(.roundedBorder)
                .padding(10)
            List(filtered) { app in
                Button {
                    onPick(app)
                } label: {
                    HStack(spacing: 8) {
                        Image(nsImage: model.icon(app.appId)).resizable().frame(width: 22, height: 22)
                        Text(app.name).lineLimit(1)
                        Spacer()
                        if model.runningAppIds.contains(app.appId) {
                            HStack(spacing: 4) {
                                Circle().fill(.green).frame(width: 5, height: 5)
                                Text("Running").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
        }
        .frame(width: 300, height: 380)
    }

    private var filtered: [AppIdentity] {
        let query = search.trimmingCharacters(in: .whitespaces)
        return model.knownApps
            .filter { !excluded.contains($0.appId) }
            .filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.appId.localizedCaseInsensitiveContains(query) }
            .sorted { (model.runningAppIds.contains($0.appId) ? 0 : 1, $0.name) < (model.runningAppIds.contains($1.appId) ? 0 : 1, $1.name) }
    }
}

/// Rules for some windows of an app, by title
private struct ExceptionsSheet: View {
    @ObservedObject var model: SettingsModel
    let app: AppIdentity
    @Environment(\.dismiss) private var dismiss
    @State private var newTitle = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: model.icon(app.appId)).resizable().frame(width: 38, height: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Title exceptions for \(app.name)").font(.title3.weight(.semibold))
                    Text("Override placement for windows whose title contains specific text.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(18)
            Divider().opacity(0.6)
            Form {
                ForEach(model.doc.exceptionIndices(app), id: \.self) { index in
                    ExceptionEditor(
                        model: model,
                        index: index,
                        isShared: model.doc.isShared(index, app, model.knownApps),
                    )
                }
                Section("New exception") {
                    HStack {
                        TextField("Window title contains", text: $newTitle, prompt: Text("e.g. Meeting"))
                            .onSubmit(add)
                        Button("Add", action: add)
                            .disabled(newTitle.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 540, height: 455)
    }

    private func add() {
        let title = newTitle.trimmingCharacters(in: .whitespaces)
        if title.isEmpty { return }
        var rule = WindowRuleDraft()
        rule.appId = app.appId
        rule.windowTitleRegexSubstring = title
        rule.commands = ["layout floating"]
        var rules = model.doc.rules
        rules.insert(rule, at: model.doc.appRuleIndex(app) ?? rules.firstIndex(where: \.isEveryWindowRule) ?? rules.count)
        model.doc.rules = rules
        newTitle = ""
    }
}

private struct ExceptionEditor: View {
    @ObservedObject var model: SettingsModel
    let index: Int
    let isShared: Bool
    @State private var title = ""

    private var rule: Binding<WindowRuleDraft> {
        model.binding(
            { $0.rules.indices.contains(index) ? $0.rules[index] : WindowRuleDraft() },
            { doc, rule in
                var rules = doc.rules
                if rules.indices.contains(index) { rules[index] = rule }
                doc.rules = rules
            },
        )
    }

    var body: some View {
        Section {
            Group {
                TextField("Title contains", text: $title)
                    .onChange(of: title) { _, title in if !title.isEmpty { rule.wrappedValue.windowTitleRegexSubstring = title } }
                Picker("Placement", selection: placementChoice) {
                    Text("Don't change").tag("")
                    Text("Tile").tag("layout tiling")
                    Text("Float").tag("layout floating")
                    Text("Pin").tag("sticky on")
                }
                .help("Pin: floats and stays visible on every workspace")
                Picker("Opens on", selection: workspaceChoice) {
                    Text("Don't change").tag("")
                    ForEach(model.workspaceNames, id: \.self) { Text("Workspace \($0)").tag($0) }
                }
                HStack {
                    Spacer()
                    Button("Remove exception", role: .destructive) {
                        var rules = model.doc.rules
                        if rules.indices.contains(index) { rules.remove(at: index) }
                        model.doc.rules = rules
                    }
                }
            }
            .disabled(isShared)
        } header: {
            Text("Windows named “\(rule.wrappedValue.windowTitleRegexSubstring)”")
        } footer: {
            if isShared {
                Text("This exception also matches other apps (“\(rule.wrappedValue.appNameRegexSubstring)”). Edit it in Automations → Window rules.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { title = rule.wrappedValue.windowTitleRegexSubstring }
        .onChange(of: rule.wrappedValue.windowTitleRegexSubstring) { _, newTitle in if newTitle != title && !title.isEmpty { title = newTitle } }
    }

    private var placementChoice: Binding<String> {
        Binding(
            get: { rule.wrappedValue.placementCommand },
            set: { newValue in
                rule.wrappedValue.setPlacementCommand(newValue)
                if rule.wrappedValue.commands.isEmpty { rule.wrappedValue.commands = ["layout floating"] }
            },
        )
    }

    private var workspaceChoice: Binding<String> {
        Binding(
            get: { rule.wrappedValue.commands.lazy.compactMap(workspaceOfMoveCommand).first ?? "" },
            set: { newValue in
                rule.wrappedValue.setWorkspace(newValue.isEmpty ? nil : newValue)
                if rule.wrappedValue.commands.isEmpty { rule.wrappedValue.commands = ["layout floating"] }
            },
        )
    }
}

/// Lays out its children in rows, wrapping like text
struct FlowLayout: SwiftUI.Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache _: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews)
        let width = rows.lazy.map { $0.last.map { $0.x + $0.size.width } ?? 0 }.max() ?? 0
        let height = rows.last?.first.map { $0.y + rows.last!.map(\.size.height).max()! } ?? 0
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache _: inout ()) {
        var index = 0
        for row in arrange(width: bounds.width, subviews) {
            for item in row {
                subviews[index].place(at: CGPoint(x: bounds.minX + item.x, y: bounds.minY + item.y), proposal: ProposedViewSize(item.size))
                index += 1
            }
        }
    }

    private func arrange(width: CGFloat, _ subviews: LayoutSubviews) -> [[(x: CGFloat, y: CGFloat, size: CGSize)]] {
        var rows: [[(x: CGFloat, y: CGFloat, size: CGSize)]] = [[]]
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if !rows[rows.count - 1].isEmpty && x + size.width > width {
                rows.append([])
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            rows[rows.count - 1].append((x, y, size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return rows
    }
}
