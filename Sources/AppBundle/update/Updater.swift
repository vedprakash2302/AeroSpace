import AppKit
import Common
import Foundation

/// A GitHub repo, from its URL, e.g. https://github.com/owner/name.git or git@github.com:owner/name.git
struct GitHubRepo: Equatable {
    let owner: String
    let name: String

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

struct UpdateChange: Equatable, Identifiable {
    let sha: String
    /// The first line of the commit message
    let title: String
    var id: String { sha }
}

enum UpdateCheckResult: Equatable {
    case upToDate
    /// Newest change first. Empty if the installed version isn't on GitHub, so the changes aren't known
    case available([UpdateChange])
}

/// The answer of https://docs.github.com/en/rest/commits/commits#compare-two-commits for `<installed>...<branch>`
func parseCompareAnswer(_ data: Data) -> UpdateCheckResult? {
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let status = json["status"] as? String else { return nil }
    switch status {
        case "identical", "behind": return .upToDate
        case "ahead", "diverged":
            let commits = json["commits"] as? [[String: Any]] ?? []
            let changes = commits.compactMap { commit -> UpdateChange? in
                guard let sha = commit["sha"] as? String else { return nil }
                let message = (commit["commit"] as? [String: Any])?["message"] as? String ?? ""
                let title = message.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? ""
                return UpdateChange(sha: sha, title: title)
            }
            return .available(changes.reversed())
        default: return nil
    }
}

/// The answer of https://docs.github.com/en/rest/commits/commits#get-a-commit for the branch: the sha of its newest commit
func parseBranchTipAnswer(_ data: Data) -> String? {
    let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    guard let sha = json?["sha"] as? String, sha.utf8.count == 40,
          sha.utf8.allSatisfy({ (48 ... 57).contains($0) || (97 ... 102).contains($0) }) else { return nil }
    return sha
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
        let api = "https://api.github.com/repos/\(repo.owner)/\(repo.name)"
        let branch = updateBranch.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? updateBranch
        do {
            let (tip, status) = try await get("\(api)/commits/\(branch)")
            guard status == 200, let revision = parseBranchTipAnswer(tip) else {
                state = .failed("Couldn't check the update branch (HTTP \(status)). Try again later.")
                return
            }
            // Compare and install the exact revision the user saw, even if the branch moves while building.
            var result = UpdateCheckResult.upToDate
            if revision != gitHash {
                let (data, compareStatus) = try await get("\(api)/compare/\(gitHash)...\(revision)")
                if compareStatus == 404 { // The installed commit may only exist locally
                    result = .available([])
                } else if compareStatus == 200, let answer = parseCompareAnswer(data) {
                    result = answer
                } else {
                    state = .failed("Couldn't read the changes (HTTP \(compareStatus)). Try again later.")
                    return
                }
            }
            lastCheck = Date()
            UserDefaults.standard.set(lastCheck, forKey: Self.lastCheckKey)
            state = switch result {
                case .upToDate: .upToDate
                case .available(let changes): .available(revision: revision, changes: changes)
            }
        } catch {
            state = .failed("Couldn't reach GitHub: \(error.localizedDescription)")
        }
    }

    private func get(_ url: String) async throws -> (Data, Int) {
        guard let url = URL(string: url) else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Aeroman/\(aeroSpaceAppVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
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
                "--repo", "https://github.com/\(repo.owner)/\(repo.name).git",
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
