@testable import AppBundle
import Common
import Foundation
import Testing

@MainActor
@Suite(.serializedGlobally)
struct UpdaterTest {
    @Test func testGitHubRepo() {
        assertEquals(GitHubRepo(url: "https://github.com/someone/Repo.git"), GitHubRepo(url: "git@github.com:someone/Repo"))
        assertEquals(GitHubRepo(url: "https://github.com/someone/Repo/")?.owner, "someone")
        assertEquals(GitHubRepo(url: "ssh://git@github.com/someone/Repo.git")?.name, "Repo")
        assertEquals(GitHubRepo(url: "https://gitlab.com/someone/Repo.git"), nil)
        assertEquals(GitHubRepo(url: "https://github.com/someone"), nil)
        assertEquals(GitHubRepo(url: "https://github.com/someone/Repo/tree/main"), nil)
        assertEquals(GitHubRepo(url: "https://github.com/someone/.."), nil)
        assertEquals(GitHubRepo(url: ""), nil)
    }

    @Test func testCompareAnswer() {
        assertEquals(parseCompareAnswer(Data(#"{"status": "identical", "commits": []}"#.utf8)), .upToDate)
        // The installed version is newer than the branch, e.g. installed from local changes
        assertEquals(parseCompareAnswer(Data(#"{"status": "behind", "commits": []}"#.utf8)), .upToDate)
        let ahead = #"""
            {"status": "ahead", "ahead_by": 2, "commits": [
                {"sha": "aaa", "commit": {"message": "Older change\n\nDetails"}},
                {"sha": "bbb", "commit": {"message": "Newer change"}}
            ]}
            """#
        assertEquals(parseCompareAnswer(Data(ahead.utf8)), .available([
            UpdateChange(sha: "bbb", title: "Newer change"),
            UpdateChange(sha: "aaa", title: "Older change"),
        ]))
        assertEquals(parseCompareAnswer(Data(#"{"status": "diverged", "commits": []}"#.utf8)), .available([]))
        assertEquals(parseCompareAnswer(Data(#"{"message": "Not Found"}"#.utf8)), nil)
        assertEquals(parseCompareAnswer(Data("not json".utf8)), nil)
    }

    @Test func testBranchTipAnswer() {
        let sha = String(repeating: "a1", count: 20)
        assertEquals(parseBranchTipAnswer(Data("{\"sha\": \"\(sha)\"}".utf8)), sha)
        assertEquals(parseBranchTipAnswer(Data(#"{"sha": "main"}"#.utf8)), nil)
        assertEquals(parseBranchTipAnswer(Data(#"{"message": "Not Found"}"#.utf8)), nil)
    }

    @Test func testBuildFromSourceCantUpdateItself() {
        #expect(!Updater.shared.canUpdate)
        assertEquals(Updater.shared.state, .idle)
    }
}
