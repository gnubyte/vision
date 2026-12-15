import XCTest
@testable import VisionHarnessCore

/// "Use worktree": the branch a first message names, and when a chat gets one.
final class AutoWorktreeTests: XCTestCase {

    // MARK: Names

    func testThePromptNamesTheBranch() {
        XCTAssertEqual(AutoWorktree.slug(fromPrompt: "Fix the login bug"), "fix-login-bug")
        XCTAssertEqual(AutoWorktree.slug(fromPrompt: "Please can you fix the login bug on Safari?"), "fix-login-bug-on-safari")
        XCTAssertEqual(AutoWorktree.slug(fromPrompt: "Let's add dark mode"), "add-dark-mode")
        XCTAssertEqual(AutoWorktree.slug(fromPrompt: "I want to RENAME UserService → AccountService"), "rename-userservice")
    }

    func testOnlyTheFirstLineAndAFewWordsCount() {
        XCTAssertEqual(AutoWorktree.slug(fromPrompt: "\n\n  Refactor parser\nThen run every test and tell me"), "refactor-parser")
        XCTAssertEqual(AutoWorktree.slug(fromPrompt: "one two three four five six seven"), "one-two-three-four-five")
        let long = AutoWorktree.slug(fromPrompt: "internationalization localization accessibility")
        XCTAssertLessThanOrEqual(long.count, 32)
        XCTAssertEqual(long, "internationalization")
        XCTAssertEqual(AutoWorktree.slug(fromPrompt: String(repeating: "x", count: 80)).count, 32)
    }

    func testANameIsAlwaysSafeAndNeverEmpty() {
        XCTAssertEqual(AutoWorktree.slug(fromPrompt: ""), "chat")
        XCTAssertEqual(AutoWorktree.slug(fromPrompt: "😀 ¿¡!!"), "chat")
        XCTAssertEqual(AutoWorktree.slug(fromPrompt: "please"), "chat")
        XCTAssertEqual(AutoWorktree.slug(fromPrompt: "../../etc/passwd; rm -rf ~"), "etc-passwd-rm-rf")
        XCTAssertEqual(AutoWorktree.slug(fromPrompt: "/deploy staging"), "deploy-staging")
        XCTAssertEqual(AutoWorktree.slug(fromPrompt: "Fix café menü"), "fix-cafe-menu")
        XCTAssertEqual(AutoWorktree.slug(fromPrompt: "Réparer le menu"), "reparer-le-menu")
    }

    func testTakenNamesGetASuffix() {
        XCTAssertEqual(AutoWorktree.uniqueName("fix") { _ in false }, "fix")
        XCTAssertEqual(AutoWorktree.uniqueName("fix") { $0 == "fix" }, "fix-2")
        XCTAssertEqual(AutoWorktree.uniqueName("fix") { ["fix", "fix-2", "fix-3"].contains($0) }, "fix-4")
    }

    // MARK: When

    private let firstMessage = AutoWorktree.ChatFacts(isCodeChat: true, hasProject: true)

    func testTheFirstMessageOfACodeChatGetsAWorktree() {
        XCTAssertTrue(AutoWorktree.shouldCreate(projectUsesWorktrees: true, chat: firstMessage))
        XCTAssertFalse(AutoWorktree.shouldCreate(projectUsesWorktrees: false, chat: firstMessage), "the checkbox is off")
    }

    func testOnlyAnUnstartedCodeChatInAProject() {
        var facts = firstMessage
        facts.hasMessages = true
        XCTAssertFalse(AutoWorktree.shouldCreate(projectUsesWorktrees: true, chat: facts), "began in the checkout: stays there")
        facts = firstMessage
        facts.inWorktree = true
        XCTAssertFalse(AutoWorktree.shouldCreate(projectUsesWorktrees: true, chat: facts), "already has one")
        facts = firstMessage
        facts.isCodeChat = false
        XCTAssertFalse(AutoWorktree.shouldCreate(projectUsesWorktrees: true, chat: facts), "a chat-mode conversation")
        facts = firstMessage
        facts.isAgent = true
        XCTAssertFalse(AutoWorktree.shouldCreate(projectUsesWorktrees: true, chat: facts), "an Agent thread")
        facts = firstMessage
        facts.hasProject = false
        XCTAssertFalse(AutoWorktree.shouldCreate(projectUsesWorktrees: true, chat: facts), "no project")
        facts = firstMessage
        facts.optedOut = true
        XCTAssertFalse(AutoWorktree.shouldCreate(projectUsesWorktrees: true, chat: facts), "chose the main checkout")
    }
}

/// The worktree a first message makes, against real git.
final class AutoWorktreeGitTests: XCTestCase {
    private var root: URL!
    private var repo: URL!
    private let git = GitWorktrees()

    override func setUpWithError() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("awt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: realpath(scratch.path, nil).map { String(cString: $0) } ?? scratch.path, isDirectory: true)
        repo = root.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        sh("git init -q -b main && git config user.email t@example.com && git config user.name T && git config commit.gpgsign false")
        try "hello\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        sh("git add -A && git commit -qm first")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func sh(_ command: String) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = repo
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try! process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    func testTheBranchIsNamedAfterThePrompt() async throws {
        let ref = try await git.create(from: repo, prompt: "Fix the login bug")
        XCTAssertEqual(ref.branch, "vision/fix-login-bug")
        XCTAssertEqual(ref.baseBranch, "main")
        XCTAssertEqual(ref.worktreePath, root.appendingPathComponent("app-worktrees/fix-login-bug").path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ref.worktreePath + "/README.md"))
    }

    func testParallelChatsWithTheSamePromptEachGetTheirOwn() async throws {
        let first = try await git.create(from: repo, prompt: "Fix the login bug")
        let second = try await git.create(from: repo, prompt: "fix login bug")
        XCTAssertEqual(second.branch, "vision/fix-login-bug-2")
        XCTAssertNotEqual(first.worktreePath, second.worktreePath)
    }

    func testTwoMadeAtTheSameMomentDontCollide() async throws {
        let git = git, repo = repo!
        async let one = git.create(from: repo, prompt: "Fix the login bug")
        async let two = git.create(from: repo, prompt: "Fix the login bug")
        let (a, b) = try await (one, two)
        XCTAssertEqual(Set([a.branch, b.branch]), ["vision/fix-login-bug", "vision/fix-login-bug-2"])
    }

    func testANameTakenByABranchOrAFolderIsSkipped() async throws {
        sh("git branch vision/add-search")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("app-worktrees/add-search-2"),
                                                withIntermediateDirectories: true)
        let ref = try await git.create(from: repo, prompt: "add search")
        XCTAssertEqual(ref.branch, "vision/add-search-3")
    }

    func testUncommittedChangesInTheCheckoutDontStopIt() async throws {
        try "changed\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let ref = try await git.create(from: repo, prompt: "work")
        XCTAssertEqual(try String(contentsOfFile: ref.worktreePath + "/README.md", encoding: .utf8), "hello\n",
                       "cut from the last commit; the checkout's edits stay where they are")
    }

    func testADetachedHeadIsReported() async throws {
        sh("git checkout -q --detach")
        do {
            _ = try await git.create(from: repo, prompt: "anything")
            XCTFail("should have thrown")
        } catch WorktreeError.detachedHead {} catch { XCTFail("\(error)") }
    }

    func testTheManualFlowKeepsItsOwnPrefix() async throws {
        let ref = try await git.create(from: repo, title: "Fix the login bug")
        XCTAssertEqual(ref.branch, "dsh/fix-the-login-bug")
    }
}
