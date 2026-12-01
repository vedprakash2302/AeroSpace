import AppKit
import Common
import SwiftUI

struct WorkspacesSection: View {
    @ObservedObject var model: SettingsModel
    @State private var newWorkspace = ""

    var body: some View {
        SectionPage(
            title: "Workspaces & Monitors",
            subtitle: "Which monitor each workspace lives on, and the arrangements AeroSpace remembers for each set of monitors.",
        ) {
            Section {
                ForEach(model.doc.workspaceAssignments, id: \.workspace) { assignment in
                    HStack {
                        Text(assignment.workspace).bold().frame(width: 60, alignment: .leading)
                        TextField("Monitor patterns", text: patternsBinding(assignment.workspace), prompt: Text("e.g. secondary, main"))
                            .labelsHidden()
                        Menu {
                            ForEach(patternSuggestions, id: \.self) { pattern in
                                Button(pattern) { addPattern(pattern, to: assignment.workspace, current: assignment.patterns) }
                            }
                        } label: {
                            Image(systemName: "plus.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("Add a monitor pattern")
                        Button {
                            model.doc.setWorkspaceAssignment(assignment.workspace, [])
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("Remove the assignment. The workspace can then appear on any monitor")
                    }
                }
                HStack {
                    TextField("Workspace", text: $newWorkspace, prompt: Text("New workspace, e.g. 6"))
                        .labelsHidden()
                        .frame(width: 200)
                    Spacer()
                    Button("Assign to Main Monitor") {
                        let name = newWorkspace.trimmingCharacters(in: .whitespaces)
                        if !name.isEmpty { model.doc.setWorkspaceAssignment(name, ["main"]) }
                        newWorkspace = ""
                    }
                    .disabled(newWorkspace.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: {
                Text("Monitor assignment")
            } footer: {
                Text("""
                    Patterns are tried in order, the first connected one wins. 'main' and 'secondary' are the main and the other \
                    monitor, a number is the monitor's position from left to right, anything else is matched against monitor names \
                    (a regular expression, case doesn't matter). Assignments win over the remembered desk arrangement.
                    """)
                .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                if (model.doc.int("config-version") ?? 1) < 2 {
                    Text("Needs config-version 2. Change it in General.").foregroundStyle(.secondary)
                } else {
                    TextField("Workspaces", text: model.binding(
                        { $0.strings("persistent-workspaces").joined(separator: ", ") },
                        { $0.setStrings("persistent-workspaces", $1.components(separatedBy: ",")) },
                    ), prompt: Text("e.g. 1, 2, 3, 4, 5"))
                }
            } header: {
                Text("Persistent workspaces")
            } footer: {
                Text("These workspaces always exist, even when empty.").font(.caption).foregroundStyle(.secondary)
            }

            Section("Connected monitors") {
                ForEach(Array(model.monitorNames.enumerated()), id: \.offset) { index, name in
                    HStack {
                        Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary).frame(width: 20)
                        Text(name)
                        if index == 0 && model.monitorNames.count > 1 { Tag("Leftmost", .gray) }
                    }
                }
            }

            Section {
                if model.desks.isEmpty {
                    Text("Nothing remembered yet").foregroundStyle(.secondary)
                }
                ForEach(model.desks, id: \.key) { desk in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(desk.monitorNames.joined(separator: " + "))
                                if desk.isCurrent { Tag("Current", .green) }
                            }
                            Text("\(desk.floatingWindowCount) floating window position\(desk.floatingWindowCount == 1 ? "" : "s") remembered")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Forget") { model.forget(desk: desk) }
                            .help(desk.isCurrent ? "The current desk is remembered again from now on" : "Forget this desk")
                    }
                }
            } header: {
                Text("Remembered desks")
            } footer: {
                Text("When the same set of monitors is connected again, AeroSpace puts workspaces and floating windows back where they were.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { model.refreshEnvironment() }
    }

    private var patternSuggestions: [String] {
        ["main", "secondary", "built-in"] + model.monitorNames.filter { $0.lowercased() != "built-in retina display" }
    }

    private func patternsBinding(_ workspace: String) -> Binding<String> {
        model.binding(
            { doc in doc.workspaceAssignments.first { $0.workspace == workspace }?.patterns.joined(separator: ", ") ?? "" },
            { doc, text in
                let patterns = text.components(separatedBy: ",")
                // Keep the row while it's being edited. An empty list would remove the assignment
                doc.setWorkspaceAssignment(workspace, patterns.allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty } ? ["main"] : patterns)
            },
        )
    }

    private func addPattern(_ pattern: String, to workspace: String, current: [String]) {
        if !current.contains(pattern) { model.doc.setWorkspaceAssignment(workspace, current + [pattern]) }
    }
}
