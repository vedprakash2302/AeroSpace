import AppKit
import Common
import Foundation

/// A GitHub repo, from its URL, e.g. https://github.com/owner/name.git or git@github.com:owner/name.git
struct GitHubRepo: Equatable {
    let owner: String
    let name: String
    var httpsURL: String { "https://github.com/\(owner)/\(name).git" }

    init?(url: String) {
        let url = url.trimmingCharacters(in: .whitespaces)
        let prefixes = ["https://github.com/", "http://github.com/", "git@github.com:", "ssh://git@github.com/"]
        guard let prefix = prefixes.first(where: { url.hasPrefix($0) }) else { return nil }
        var path = String(url.dropFirst(prefix.count))
        if path.hasSuffix("/") { path = String(path.dropLast()) }
        if path.hasSuffix(".git") { path = String(path.dropLast(4)) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && allowed.isSuperset(of: CharacterSet(charactersIn: $0)) }) else { return nil }
        owner = parts[0]
        name = parts[1]
    }
}

/// Checks GitHub for newer commits on the branch that the app was built from, and installs them: the app is built from
/// a copy of the source of its own, and replaces itself once the build succeeds. See: script/aeroman-update.sh
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(revision: String, changes: [UpdateChange])
        /// What the update is busy with, e.g. "Building"
        case updating(String)
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var lastCheck: Date? = UserDefaults.standard.object(forKey: lastCheckKey) as? Date
    @Published var checksAutomatically: Bool = UserDefaults.standard.object(forKey: autoCheckKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(checksAutomatically, forKey: Self.autoCheckKey) }
    }

    private var automaticChecks: Task<(), any Error>? = nil

    private init() {}

    private static let lastCheckKey = "AeromanLastUpdateCheck"
    private static let autoCheckKey = "AeromanChecksForUpdatesAutomatically"

    private var repo: GitHubRepo? { updateRepoUrl.flatMap(GitHubRepo.init(url:)) }
    private var updateScript: URL? { Bundle.main.url(forResource: "aeroman-update", withExtension: "sh") }

    /// Only the installed app knows where it came from. A build from the source tree can't replace itself
    var canUpdate: Bool { repo != nil && updateBranch != nil && updateScript != nil }

    var sourceDescription: String {
        guard let repo, let updateBranch else { return "" }
        return "\(repo.owner)/\(repo.name) · \(updateBranch)"
    }

    var isAvailable: Bool {
        if case .available = state { return true }
        return false
    }

    var isBusy: Bool {
        switch state {
            case .checking, .updating: true
            default: false
        }
    }

    var logUrl: URL { FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/Aeroman/update.log") }
    private var cacheDir: URL { FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Caches/\(aeroSpaceAppId)") }
    private var statusUrl: URL { cacheDir.appending(path: "update-status") }

    /// Checks once a day while it's on
    func startAutomaticChecks() {
        guard canUpdate, automaticChecks == nil else { return }
        automaticChecks = Task.startUnstructured { @MainActor [self] in
            try await Task.sleep(for: .seconds(30)) // Not during startup
            while true {
                let isDue = self.lastCheck.map { Date().timeIntervalSince($0) > 20 * 3600 } ?? true
                if self.checksAutomatically && isDue && !self.isBusy && !self.isAvailable { await self.check() }
                try await Task.sleep(for: .seconds(3600))
            }
        }
    }

    func check() async {
        guard canUpdate, let repo, let updateBranch, !isBusy else { return }
        state = .checking
        do {
            let result = try await GitUpdateCheck(
                remote: repo.httpsURL, branch: updateBranch, installed: gitHash,
                history: Bundle.main.url(forResource: "update-history", withExtension: "txt"),
            ).check()
            lastCheck = Date()
            UserDefaults.standard.set(lastCheck, forKey: Self.lastCheckKey)
            state = switch result {
                case .upToDate: .upToDate
                case .available(let revision, let changes): .available(revision: revision, changes: changes)
            }
        } catch {
            state = .failed("Couldn't check for updates: \(error.localizedDescription)")
        }
    }

    /// Builds the newest version in the background. The app keeps working meanwhile, and is restarted once the new
    /// version is installed. If anything fails, the installed app stays as it is
    func update() {
        guard case .available(let revision, _) = state, let repo, let updateBranch, let updateScript else { return }
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: logUrl.deletingLastPathComponent(), withIntermediateDirectories: true)
            fileManager.createFile(atPath: logUrl.path, contents: nil)
            try? fileManager.removeItem(at: statusUrl)
            let log = try FileHandle(forWritingTo: logUrl)
            let process = Process()
            process.executableURL = URL(filePath: "/bin/bash")
            process.arguments = [
                updateScript.path,
                "--repo", repo.httpsURL,
                "--branch", updateBranch,
                "--revision", revision,
                "--app", Bundle.main.bundlePath,
                "--status-file", statusUrl.path,
            ]
            process.standardOutput = log
            process.standardError = log
            process.standardInput = FileHandle.nullDevice
            var environment = ProcessInfo.processInfo.environment
            environment["AEROMAN_RELAUNCH_CONFIG"] = serverArgs.configLocation == nil ? nil : configUrl.path
            environment["AEROMAN_RELAUNCH_READ_ONLY"] = serverArgs.isReadOnly ? "1" : nil
            process.environment = environment
            try process.run()
            state = .updating("Starting")
            Task.startUnstructured { @MainActor in await self.followUpdate(process) }
        } catch {
            state = .failed("Couldn't start the update: \(error.localizedDescription)")
        }
    }

    private func followUpdate(_ process: Process) async {
        while process.isRunning {
            if let phase = try? String(contentsOf: statusUrl, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               !phase.isEmpty
            {
                state = .updating(phase)
            }
            try? await Task.sleep(for: .milliseconds(400))
        }
        // On success, the app is quit and started again before the script ends
        state = .failed(process.terminationStatus == 0 ? "Reopen Aeroman to use the update." : "Couldn't finish the update. See the log for details.")
    }

    func showLog() {
        NSWorkspace.shared.open(logUrl)
    }
}
