import Common
import ServiceManagement
import SwiftUI

struct GeneralPane: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(spacing: 0) {
            PaneHeaderBar("General")
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    SettingHeading("Startup")
                    SettingSwitch(title: "Open Aeroman at login", isOn: model.boolBinding("start-at-login", default: false))
                    if let problem = model.loginItemProblem {
                        SettingRow(title: problem) {
                            Button("Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                        }
                    }
                    SettingHeading("Updates")
                    UpdatesSection()
                    SettingHeading("Configuration")
                    HStack(spacing: 9) {
                        Image(systemName: "doc.text").foregroundStyle(.secondary)
                        Button(model.fileUrl.lastPathComponent) { model.revealConfigFile() }
                            .buttonStyle(.link).lineLimit(1)
                            .help("Show \(model.fileUrl.path) in Finder")
                        Text("Format v\(model.doc.int("config-version") ?? 1)").font(.callout).foregroundStyle(.secondary)
                        if model.doc.isConfigVersionOutdated {
                            Button("Update to v\(ConfigVersion.max.rawValue)") { model.doc.updateConfigVersion() }
                                .help("Keep workspaces named in your shortcuts available when empty")
                        }
                        Spacer()
                        Button("Edit configuration…") { model.isShowingConfigEditor = true }
                    }
                    .frame(minHeight: 40)
                    SettingSwitch(title: "Reload external edits", isOn: model.boolBinding("auto-reload-config", default: false),
                                  help: "Apply changes made in a text editor automatically. Settings always applies valid changes as you make them.")
                    SettingRow(title: "Restore a previous version", help: "A backup is made before the first save. You can undo a restore with ⌘Z.") {
                        Menu("Backups") {
                            let backups = model.backups
                            if backups.isEmpty { Text("No backups yet") }
                            ForEach(backups.prefix(20), id: \.self) { url in
                                Button(backupTitle(url)) { model.restoreBackup(url) }
                            }
                        }.fixedSize()
                    }
                    Text("Saving in Settings rewrites the file and removes custom comments.")
                        .font(.caption).foregroundStyle(.secondary).padding(.top, 8)
                }.padding(.bottom, 20)
            }
        }
    }

    private func backupTitle(_ url: URL) -> String {
        let stamp = url.deletingPathExtension().lastPathComponent.replacing("aerospace-", with: "")
        let parser = DateFormatter()
        parser.dateFormat = "yyyy-MM-dd'T'HH-mm-ss.SSS"
        guard let date = parser.date(from: String(stamp.prefix(23))) else { return stamp }
        return date.formatted(date: .abbreviated, time: .standard)
    }
}
