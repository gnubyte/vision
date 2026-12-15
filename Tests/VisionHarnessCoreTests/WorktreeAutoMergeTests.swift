import XCTest
@testable import VisionHarnessCore

/// Auto-merge against real git: fast-forward, merge commit, conflict abort, and the refusals.
final class WorktreeAutoMergeTests: XCTestCase {
    private var root: URL!
    private var repo: URL!
    private let git = GitWorktrees()

    override func setUpWithError() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("am-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: realpath(scratch.path, nil).map { String(cString: $0) } ?? scratch.path, isDirectory: true)
        repo = root.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        sh("git init -q -b main && git config user.email t@example.com && git config user.name T && git config commit.gpgsign false")
        try write("README.md", "hello\n", in: repo)
        sh("git add -A && git commit -qm first")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func sh(_ command: String, in directory: URL? = nil) -> (code: Int32, out: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = directory ?? repo
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try! process.run()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    private func write(_ name: String, _ text: String, in folder: URL) throws {
        try text.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func commit(_ name: String, _ text: String, in folder: URL, message: String) throws {
        try write(name, text, in: folder)
        sh("git add -A && git commit -qm '\(message)'", in: folder)
    }

    private func rev(_ ref: String) -> String {
        sh("git rev-parse \(ref)").out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testFastForwardsWhenTheBaseHasNotMoved() async throws {
        let ref = try await git.create(from: repo, title: "Feature")
        let tree = URL(fileURLWithPath: ref.worktreePath)
        try commit("a.txt", "a\n", in: tree, message: "add a")
        try commit("b.txt", "b\n", in: tree, message: "add b")

        let result = await git.autoMerge(ref, title: "Feature")
        XCTAssertEqual(result, .fastForwarded(commits: 2))
        XCTAssertTrue(result.merged)
        XCTAssertEqual(rev("main"), rev(ref.branch), "main moved up to the branch, no merge commit")
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent("b.txt").path))
        XCTAssertNotNil(result.notice(for: ref)?.contains("fast-forwarded"))

        // Nothing new since: nothing happens, and nothing is said.
        let again = await git.autoMerge(ref, title: "Feature")
        XCTAssertEqual(again, .nothingToMerge)
        XCTAssertNil(again.notice(for: ref))
    }

    func testMakesAMergeCommitWhenTheBaseMovedOn() async throws {
        let ref = try await git.create(from: repo, title: "Side")
        try commit("feature.txt", "f\n", in: URL(fileURLWithPath: ref.worktreePath), message: "feature")
        try commit("other.txt", "o\n", in: repo, message: "meanwhile on main")

        let result = await git.autoMerge(ref, title: "Side")
        XCTAssertEqual(result, .mergeCommit(commits: 1))
        let parents = sh("git rev-list --parents -n 1 main").out.split(separator: " ")
        XCTAssertEqual(parents.count, 3, "a merge commit has two parents")
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent("feature.txt").path))
    }

    func testAConflictIsAbortedAndLeavesTheBaseAlone() async throws {
        let ref = try await git.create(from: repo, title: "Clash")
        try commit("README.md", "from the branch\n", in: URL(fileURLWithPath: ref.worktreePath), message: "branch edit")
        try commit("README.md", "from main\n", in: repo, message: "main edit")
        let before = rev("main")

        let result = await git.autoMerge(ref, title: "Clash")
        XCTAssertEqual(result, .conflict(files: ["README.md"]))
        XCTAssertTrue(result.isProblem)
        XCTAssertEqual(rev("main"), before)
        XCTAssertEqual(sh("git status --porcelain").out, "", "no half-merged state is left behind")
        XCTAssertNotEqual(sh("git rev-parse --verify --quiet MERGE_HEAD").code, 0)
        XCTAssertTrue(result.notice(for: ref)?.contains("aborted") ?? false)
    }

    func testUncommittedEditsWaitButUntrackedFilesDoNot() async throws {
        let ref = try await git.create(from: repo, title: "Wip")
        let tree = URL(fileURLWithPath: ref.worktreePath)
        try commit("done.txt", "d\n", in: tree, message: "done part")
        try write("README.md", "half-edited\n", in: tree)
        let waited = await git.autoMerge(ref, title: "Wip")
        XCTAssertEqual(waited, .skippedUncommitted(files: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent("done.txt").path))

        sh("git checkout -- README.md", in: tree)
        try write("build.log", "noise\n", in: tree)   // untracked output
        let merged = await git.autoMerge(ref, title: "Wip")
        XCTAssertEqual(merged, .fastForwarded(commits: 1))
    }

    func testRefusesWhenTheMainCheckoutIsOnAnotherBranchOrDirty() async throws {
        let ref = try await git.create(from: repo, title: "Elsewhere")
        try commit("x.txt", "x\n", in: URL(fileURLWithPath: ref.worktreePath), message: "x")
        sh("git switch -q -c other")
        guard case .refused(let why) = await git.autoMerge(ref, title: "Elsewhere") else { return XCTFail("should refuse") }
        XCTAssertTrue(why.contains("“other”"))

        sh("git switch -q main")
        try write("README.md", "dirty\n", in: repo)
        guard case .refused(let dirty) = await git.autoMerge(ref, title: "Elsewhere") else { return XCTFail("should refuse") }
        XCTAssertTrue(dirty.contains("uncommitted"))
    }

    func testTheSettingDecodesFromOlderChats() throws {
        let old = #"{"repoPath":"/r","worktreePath":"/w","branch":"dsh/x","baseBranch":"main","createdAt":0}"#
        let ref = try JSONDecoder().decode(WorktreeRef.self, from: Data(old.utf8))
        XCTAssertNil(ref.autoMerge)
        var on = ref
        on.autoMerge = true
        let back = try JSONDecoder().decode(WorktreeRef.self, from: JSONEncoder().encode(on))
        XCTAssertEqual(back.autoMerge, true)
    }
}
