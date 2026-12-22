import XCTest
@testable import VisionHarnessCore

/// New files in a project that git put there (a pull, a checkout) aren't the agent's work.
final class GitWrittenTests: XCTestCase {
    private func git(_ folder: URL, _ args: String...) async throws {
        let who = ["-c", "user.name=Vision Tests", "-c", "user.email=tests@example.invalid", "-c", "commit.gpgsign=false"]
        let run = GitSync.processRunner()
        let result = await run(folder.path, who + args, 15)
        XCTAssertEqual(result.code, 0, result.output)
    }

    func testFilesAsTheLastCommitHasThemAreNotTheAgents() async throws {
        let root = FleetTestDirectory("vision-git-written")
        defer { root.remove() }
        for name in ["pulled.html", "changed.html", "my page [1].html"] { try root.write(name, "one") }
        try await git(root.url, "init", "-q")
        try await git(root.url, "add", "-A")
        try await git(root.url, "commit", "-q", "-m", "one")
        try root.write("changed.html", "two")
        try root.write("new.html", "x")
        let base = root.url.standardizedFileURL.path + "/"
        let names = ["pulled.html", "changed.html", "my page [1].html", "new.html"]

        // The commit came from somewhere else: it is older than the turn.
        let later = Date(timeIntervalSinceNow: 60)
        let left = await GitWritten.strip(names.map { base + $0 }, in: root.url, since: later)
        XCTAssertEqual(left, ["changed.html", "new.html"].map { base + $0 })
        // The agent committed its own work meanwhile: that is still its work.
        let earlier = Date(timeIntervalSinceNow: -600)
        let all = await GitWritten.strip(names.map { base + $0 }, in: root.url, since: earlier)
        XCTAssertEqual(all, names.map { base + $0 })
    }

    func testWhereGitCannotSayTheFilesStay() async throws {
        let root = FleetTestDirectory("vision-git-written")
        defer { root.remove() }
        let page = try root.write("web/index.html", "x")
        let path = page.standardizedFileURL.path
        let plain = await GitWritten.strip([path], in: root.url, since: .distantPast)
        XCTAssertEqual(plain, [path], "no repository")
        // One with no commit yet, and a git that fails.
        try await git(root.url, "init", "-q")
        try await git(root.url, "add", "-A")
        let fresh = await GitWritten.strip([path], in: root.url, since: .distantPast)
        XCTAssertEqual(fresh, [path])
        let failing: GitSync.Runner = { _, _, _ in (code: 1, output: "fatal") }
        let failed = await GitWritten.strip([path], in: root.url, since: .distantPast, run: failing)
        XCTAssertEqual(failed, [path])
        let none = await GitWritten.strip([], in: root.url, since: .distantPast, run: failing)
        XCTAssertEqual(none, [])
    }
}
