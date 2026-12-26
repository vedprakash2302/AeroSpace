import Foundation

struct UpdateChange: Equatable, Identifiable {
    let sha: String
    let title: String
    var id: String { sha }
}

enum UpdateCheckResult: Equatable {
    case upToDate
    case available(revision: String, changes: [UpdateChange])
}

enum UpdateCheckError: LocalizedError, Equatable {
    case missingBranch(String)
    case invalidResponse
    case unknownHistory
    case gitFailed(Int32)
    case timedOut

    var errorDescription: String? {
        switch self {
            case .missingBranch(let branch): "Couldn't find the branch ‘\(branch)’ on GitHub."
            case .invalidResponse: "Git returned an invalid branch revision."
            case .unknownHistory: "Couldn't verify the installed revision. Reinstall from a full clone to check for updates."
            case .gitFailed(let status): "Git couldn't read the update repository (exit \(status)). Check your connection and try again."
            case .timedOut: "Git timed out. Check your connection and try again."
        }
    }
}

/// Both manual and automatic checks use Git's HTTPS transport, independent of GitHub's REST API quota.
struct GitUpdateCheck {
    let remote: String
    let branch: String
    let installed: String
    let history: URL?

    func check() async throws -> UpdateCheckResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try checkInTemporaryDirectory() })
            }
        }
    }

    private func checkInTemporaryDirectory() throws -> UpdateCheckResult {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appending(path: "aeroman-check-\(UUID().uuidString)")
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        let git = UpdateGit(directory: directory, deadline: .now() + 20)
        let ref = "refs/heads/\(branch)"
        let answer: String
        do {
            answer = try git.run(["ls-remote", "--exit-code", "--refs", "--", remote, ref])
        } catch UpdateCheckError.gitFailed(2) {
            throw UpdateCheckError.missingBranch(branch)
        }
        guard let revision = parseBranchTipAnswer(answer, ref: ref) else { throw UpdateCheckError.invalidResponse }
        if revision == installed { return .upToDate }

        // The app can include local commits GitHub has never seen. Only trust the history for this build.
        let known = try installedHistory()
        if known?.contains(revision) == true { return .upToDate }

        // Pin the changelog and the eventual install to the same revision, even if the branch advances.
        do {
            let changes = try fetchChanges(git, revision: revision, known: known)
            return .available(revision: revision, changes: changes)
        } catch where known != nil {
            // A changelog failure shouldn't block an update we already verified locally.
            return .available(revision: revision, changes: [])
        }
    }

    private func installedHistory() throws -> Set<String>? {
        guard let history else { return nil }
        let hashes = try String(contentsOf: history, encoding: .utf8).split(separator: "\n").map(String.init)
        return hashes.first == installed ? Set(hashes) : nil
    }

    private func fetchChanges(_ git: UpdateGit, revision: String, known: Set<String>?) throws -> [UpdateChange] {
        // Fetch only commit objects, without checking out any files or fetching tags.
        try git.run(["init", "--quiet", "--bare", "--template="])
        try git.run(["fetch", "--quiet", "--no-tags", "--no-auto-maintenance", "--filter=tree:0", "--", remote, revision])
        // For a shallow build, the remote must contain the installed commit to establish the comparison.
        let range = known == nil ? "\(installed)..\(revision)" : revision
        let log: String
        do {
            log = try git.run(["log", "--format=%H%x09%s", range, "--"])
        } catch UpdateCheckError.gitFailed where known == nil {
            throw UpdateCheckError.unknownHistory
        }
        return log.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2 else { return nil }
            let sha = String(fields[0])
            if known?.contains(sha) == true { return nil }
            return UpdateChange(sha: sha, title: String(fields[1]))
        }
    }
}

/// `ls-remote` takes patterns, so check the full ref as well as the object ID.
func parseBranchTipAnswer(_ answer: String, ref: String) -> String? {
    let fields = answer.split(separator: "\t", omittingEmptySubsequences: false)
    guard fields.count == 2, fields[1] == "\(ref)\n" || fields[1] == ref else { return nil }
    let sha = fields[0].utf8
    guard sha.count == 40, sha.contains(where: { $0 != 48 }),
          sha.allSatisfy({ (48 ... 57).contains($0) || (97 ... 102).contains($0) }) else { return nil }
    return String(fields[0])
}

/// Synchronous, run on a utility queue. All commands in one check share a single deadline.
struct UpdateGit {
    let directory: URL
    let deadline: DispatchTime

    @discardableResult func run(_ arguments: [String]) throws -> String {
        guard DispatchTime.now() < deadline else { throw UpdateCheckError.timedOut }
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/git")
        process.currentDirectoryURL = directory
        process.arguments = ["-c", "credential.helper="] + arguments
        // A background check must never ask for credentials or rewrite GitHub HTTPS URLs to SSH.
        process.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "GIT_TERMINAL_PROMPT": "0", "GIT_ASKPASS": "/usr/bin/false",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_NO_LAZY_FETCH": "1",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // A long log can fill a pipe before the process exits. Spool it in the disposable directory.
        let output = directory.appending(path: "stdout")
        try Data().write(to: output)
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        process.standardOutput = handle
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        if finished.wait(timeout: deadline) == .timedOut {
            // Process launches Git in its own process group, including its HTTPS helper.
            let pid = process.processIdentifier
            if process.isRunning, pid > 0 {
                kill(getpgid(pid) == pid ? -pid : pid, SIGKILL)
            }
            throw UpdateCheckError.timedOut
        }
        guard process.terminationStatus == 0 else { throw UpdateCheckError.gitFailed(process.terminationStatus) }
        return try String(contentsOf: output, encoding: .utf8)
    }
}
