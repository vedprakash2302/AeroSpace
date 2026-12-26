@testable import AppBundle
import Common
import Foundation
import Testing

@MainActor
@Suite(.serializedGlobally)
struct UpdaterTest {
    @Test func testGitHubRepo() {
        assertEquals(GitHubRepo(url: "https://github.com/someone/Repo.git"), GitHubRepo(url: "git@github.com:someone/Repo"))
        assertEquals(GitHubRepo(url: "git@github.com:someone/Repo")?.httpsURL, "https://github.com/someone/Repo.git")
        assertEquals(GitHubRepo(url: "https://github.com/someone/Repo/")?.owner, "someone")
        assertEquals(GitHubRepo(url: "ssh://git@github.com/someone/Repo.git")?.name, "Repo")
        assertEquals(GitHubRepo(url: "https://gitlab.com/someone/Repo.git"), nil)
        assertEquals(GitHubRepo(url: "https://github.com/someone"), nil)
        assertEquals(GitHubRepo(url: "https://github.com/someone/Repo/tree/main"), nil)
        assertEquals(GitHubRepo(url: "https://github.com/someone/.."), nil)
        assertEquals(GitHubRepo(url: ""), nil)
    }

    @Test func testBranchTipAnswer() {
        let sha = String(repeating: "a1", count: 20)
        let ref = "refs/heads/fix/updates"
        let answer = "\(sha)\t\(ref)\n"
        assertEquals(parseBranchTipAnswer(answer, ref: ref), sha)
        for invalid in [
            "", "\(sha)\trefs/tags/fix/updates\n", "\(sha)\t\(ref)-old\n", answer + answer,
            "\(sha) \(ref)\n", "\(sha.dropLast())\t\(ref)\n", "g\(sha.dropFirst())\t\(ref)\n",
            "\(String(repeating: "0", count: 40))\t\(ref)\n",
        ] {
            #expect(parseBranchTipAnswer(invalid, ref: ref) == nil)
        }
    }

    @Test func testCheckAgainstLocalBranch() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let git = UpdateGit(directory: directory, deadline: .now() + 20)
        let history = directory.appending(path: "update-history.txt")
        try git.run(["init", "--quiet", "--initial-branch=fix/updates", "--template="])
        try git.run(["config", "uploadpack.allowFilter", "true"])
        func commit(_ message: String) throws -> String {
            try git.run(["-c", "user.name=Test", "-c", "user.email=test@example.org", "commit", "--quiet", "--allow-empty", "-m", message])
            return try git.run(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
        }
        func check(_ installed: String, history: URL?) async throws -> UpdateCheckResult {
            try await GitUpdateCheck(remote: directory.absoluteString, branch: "fix/updates", installed: installed, history: history).check()
        }
        let base = try commit("Already installed")
        #expect(try await check(base, history: nil) == .upToDate)

        // The installed revision is local and the update branch still points to its parent.
        try git.run(["switch", "--quiet", "-c", "local"])
        let local = try commit("Local fix")
        try git.run(["rev-list", "HEAD"]).write(to: history, atomically: true, encoding: .utf8)
        #expect(try await check(local, history: history) == .upToDate)
        await #expect(throws: UpdateCheckError.unknownHistory) { try await check(local, history: nil) }

        // A diverged branch should show only changes that aren't in the installed history.
        try git.run(["switch", "--quiet", "fix/updates"])
        let first = try commit("First change\n\nDetails")
        let second = try commit("Second change • 新")
        let update = UpdateCheckResult.available(revision: second, changes: [
            UpdateChange(sha: second, title: "Second change • 新"),
            UpdateChange(sha: first, title: "First change"),
        ])
        #expect(try await check(local, history: history) == update)
        #expect(try await check(base, history: nil) == update)
        try git.run(["rev-list", "HEAD"]).write(to: history, atomically: true, encoding: .utf8)
        // History for another build must not suppress a real update.
        #expect(try await check(base, history: history) == update)
    }

    @Test func testMissingBranchAndUnavailableChangelog() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let git = UpdateGit(directory: directory, deadline: .now() + 20)
        try git.run(["init", "--quiet", "--bare", "--template="])
        let history = directory.appending(path: "update-history.txt")
        let installed = String(repeating: "1", count: 40)
        try installed.write(to: history, atomically: true, encoding: .utf8)
        let check = GitUpdateCheck(remote: directory.absoluteString, branch: "main", installed: installed, history: history)
        await #expect(throws: UpdateCheckError.missingBranch("main")) { try await check.check() }

        // The remote advertises a tip but can't provide the object when asked for its log.
        let tip = String(repeating: "2", count: 40)
        try (tip + "\n").write(to: directory.appending(path: "refs/heads/main"), atomically: true, encoding: .utf8)
        #expect(try await check.check() == .available(revision: tip, changes: []))
    }

    @Test func testGitFailureAndTimeout() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let git = UpdateGit(directory: directory, deadline: .now() + 10)
        #expect(throws: UpdateCheckError.gitFailed(128)) { try git.run(["ls-remote", "--", directory.absoluteString]) }
        let slow = UpdateGit(directory: directory, deadline: .now() + .milliseconds(100))
        #expect(throws: UpdateCheckError.timedOut) { try slow.run(["-c", "alias.slow=!sleep 10", "slow"]) }
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    @Test func testBuildFromSourceCantUpdateItself() {
        #expect(!Updater.shared.canUpdate)
        assertEquals(Updater.shared.state, .idle)
    }
}
