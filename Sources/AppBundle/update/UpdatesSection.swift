import AppKit
import Common
import SwiftUI

/// Settings → General: the installed version, checking for updates and installing them
struct UpdatesSection: View {
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        Section {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(aeroSpaceAppName) \(aeroSpaceAppVersion)").font(.body.weight(.medium))
                    Text(statusText)
                        .font(.callout)
                        .foregroundStyle(isFailed ? Color.red : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                trailingControl
            }

            if case .available(_, let changes) = updater.state, !changes.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(changes.prefix(8)) { change in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("•").foregroundStyle(.tertiary)
                            Text(change.title).lineLimit(2)
                        }
                        .font(.callout)
                    }
                    if changes.count > 8 {
                        Text("and \(changes.count - 8) more").font(.callout).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }

            if case .updating = updater.state {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView().progressViewStyle(.linear)
                    Text("\(aeroSpaceAppName) keeps working while the new version builds, which takes a few minutes. It restarts once it's ready.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if updater.canUpdate {
                Toggle("Check for updates automatically", isOn: $updater.checksAutomatically)
            }
        } header: {
            Text("Updates")
        } footer: {
            Text(footerText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var trailingControl: some View {
        if !updater.canUpdate {
            EmptyView()
        } else {
            HStack(spacing: 8) {
                switch updater.state {
                    case .available:
                        Button("Update Now") { updater.update() }
                            .buttonStyle(.borderedProminent)
                    case .updating:
                        Button("Show Log") { updater.showLog() }
                    case .failed where hasLog:
                        Button("Show Log") { updater.showLog() }
                        checkButton
                    case .checking:
                        ProgressView().controlSize(.small)
                    case .idle, .upToDate, .failed:
                        checkButton
                }
            }
        }
    }

    private var checkButton: some View {
        Button("Check for Updates") {
            Task.startUnstructured { await updater.check() }
        }
    }

    private var hasLog: Bool { FileManager.default.fileExists(atPath: updater.logUrl.path) }

    private var isFailed: Bool {
        if case .failed = updater.state { return true }
        return false
    }

    private var statusText: String {
        guard updater.canUpdate else { return "Built from source. Only the installed app can update itself" }
        return switch updater.state {
            case .idle: updater.lastCheck.map { "Last checked \($0.formatted(.relative(presentation: .named)))" } ?? "Not checked yet"
            case .checking: "Checking for updates…"
            case .upToDate: "Up to date"
            case .available(let revision, _): "Update available · \(revision.prefix(8))"
            case .updating(let phase): "\(phase)…"
            case .failed(let problem): problem
        }
    }

    private var footerText: String {
        guard updater.canUpdate else { return "Install it with script/install-aeroman.sh from the source folder." }
        return "Updates come from \(updater.sourceDescription) on GitHub. Version \(gitShortHash)."
    }
}

/// The menu bar menu offers the update once it's known
struct UpdateMenuItem: View {
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        if updater.isAvailable {
            Button {
                SettingsWindowController.shared.show(section: .general)
            } label: {
                Label("Update Available…", systemImage: "arrow.down.circle")
            }
            Divider()
        }
    }
}

@MainActor
func checkForUpdatesButton() -> some View {
    Button("Check for Updates…") {
        SettingsWindowController.shared.show(section: .general)
        Task.startUnstructured { await Updater.shared.check() }
    }
}
