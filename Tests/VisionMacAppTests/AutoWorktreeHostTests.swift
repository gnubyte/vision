import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// "Use worktree" end to end: a code chat's first message makes its worktree, the chat moves into it and the turn
/// runs there; when git can't, the message waits for the user's choice.
@MainActor
final class AutoWorktreeHostTests: XCTestCase {
    private var dir: URL!
    private var repo: URL!
    private var defaultsSuite: String!
    private var prefsSuite: String!
    private var transport: AppTransport!
    private var prefs: WorktreePreferences!

    override func setUp() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("vision-awt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        // Git reports real paths, and the temp folder sits behind a symlink.
        dir = URL(fileURLWithPath: realpath(scratch.path, nil).map { String(cString: $0) } ?? scratch.path, isDirectory: true)
        repo = dir.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        sh("git init -q -b main && git config user.email t@example.com && git config user.name T && git config commit.gpgsign false"
           + " && echo hi > README.md && git add -A && git commit -qm first")

        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
        FakeModelServer.reset { _, _ in .text("Done.") }
        defaultsSuite = ThrowawayDefaults.suiteName("vision-awt-tests")
        prefsSuite = ThrowawayDefaults.suiteName("vision-awt-prefs")
        let config = AppConfig(defaults: UserDefaults(suiteName: defaultsSuite)!, secrets: MemorySecretStore())
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1", model: "stub-model"))
        config.preset = PermissionPreset.workspaceWrite.rawValue
        config.computerToolsEnabled = false
        config.gitAutoSync = false
        let support = dir.appendingPathComponent("support", isDirectory: true)
        transport = AppTransport(config: config, log: ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true)),
                                 queueFile: dir.appendingPathComponent("task-queue.json"),
                                 skillLocations: SkillLocations(home: dir, appSupport: support),
                                 vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
        transport.retryPolicy = RetryPolicy(delay: { _ in 0.02 })
        prefs = WorktreePreferences(defaults: UserDefaults(suiteName: prefsSuite)!)
        transport.worktreePreferences = prefs
    }

    override func tearDown() async throws {
        transport?.stopAll()
        try? await Task.sleep(nanoseconds: 50_000_000)
        OpenAIClient.protocolClassesForTesting = nil
        for suite in [defaultsSuite, prefsSuite].compactMap({ $0 }) {
            ThrowawayDefaults.remove(suite)
        }
        PromptHistoryStore.waitForWrites()  // a prompt-history write still queued would put the folder back
        try? FileManager.default.removeItem(at: dir)
        transport = nil
    }

    @discardableResult
    private func sh(_ command: String, in folder: URL? = nil) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = folder ?? repo
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try! process.run()
        process.waitUntilExit()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    private func codeChat(in folder: URL) -> SessionVM {
        let vm = transport.newSession(cwd: folder.path)
        transport.setBucket(.code, of: vm)
        return vm
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func replied(_ vm: SessionVM) -> Bool {
        !vm.running && vm.entries.contains { $0.message?.role == .assistant }
    }

    func testTheFirstMessageMakesAWorktreeAndRunsThere() async throws {
        await prefs.resolve(repo.path)
        prefs.setUsesWorktrees(true, for: repo.path)
        let vm = codeChat(in: repo)
        XCTAssertTrue(transport.send("Fix the login bug", sessionID: vm.id))
        XCTAssertTrue(vm.worktreeSetup?.isCreating == true, "“Creating worktree…” at once; git runs in the background")
        try await waitUntil("the reply") { replied(vm) }

        let worktree = try XCTUnwrap(vm.worktree)
        XCTAssertEqual(worktree.branch, "vision/fix-login-bug")
        XCTAssertEqual(worktree.repoPath, repo.path)
        XCTAssertEqual(vm.cwd, worktree.worktreePath)
        XCTAssertEqual(vm.projectPath, repo.path, "it still files under the repository")
        XCTAssertEqual(transport.log.session(vm.id)?.worktree, worktree, "stored, so it reopens in the worktree")
        XCTAssertEqual(transport.log.session(vm.id)?.cwd, worktree.worktreePath)
        let system = FakeModelServer.seen.first { $0.fresh }?.messages.first { $0["role"] == "system" }?["content"] ?? ""
        XCTAssertTrue(system.contains(worktree.worktreePath), "the turn ran in the worktree")
        XCTAssertTrue(sh("git branch --list 'vision/*'").contains("vision/fix-login-bug"))
    }

    func testParallelChatsGetTheirOwnWorktrees() async throws {
        await prefs.resolve(repo.path)
        prefs.setUsesWorktrees(true, for: repo.path)
        let one = codeChat(in: repo)
        let two = codeChat(in: repo)
        transport.send("Fix the login bug", sessionID: one.id)
        transport.send("Fix the login bug", sessionID: two.id)
        try await waitUntil("both replies") { replied(one) && replied(two) }
        XCTAssertNotNil(one.worktree)
        XCTAssertNotNil(two.worktree)
        XCTAssertNotEqual(one.worktree?.worktreePath, two.worktree?.worktreePath)
        XCTAssertEqual(Set([one.worktree?.branch, two.worktree?.branch]), ["vision/fix-login-bug", "vision/fix-login-bug-2"])
    }

    func testLaterMessagesStayInTheSameWorktree() async throws {
        await prefs.resolve(repo.path)
        prefs.setUsesWorktrees(true, for: repo.path)
        let vm = codeChat(in: repo)
        transport.send("First", sessionID: vm.id)
        try await waitUntil("the reply") { replied(vm) }
        let first = vm.worktree
        XCTAssertFalse(transport.needsNewWorktree(vm))
        transport.send("Second", sessionID: vm.id)
        try await waitUntil("the second reply") { !vm.running && vm.entries.filter { $0.message?.role == .assistant }.count == 2 }
        XCTAssertEqual(vm.worktree, first)
    }

    func testOffOrInChatModeNothingChanges() async throws {
        await prefs.resolve(repo.path)
        let off = codeChat(in: repo)
        XCTAssertFalse(transport.needsNewWorktree(off), "the checkbox is off by default")
        prefs.setUsesWorktrees(true, for: repo.path)
        let conversation = transport.newSession(cwd: repo.path)
        transport.setBucket(.chat, of: conversation)
        XCTAssertFalse(transport.needsNewWorktree(conversation), "only code chats")
        let begun = codeChat(in: repo)
        begun.worktreeOptOut = true
        XCTAssertFalse(transport.needsNewWorktree(begun))
    }

    func testTheChoiceIsKeptForTheRepositoryNotTheFolder() async throws {
        await prefs.resolve(repo.path)
        prefs.setUsesWorktrees(true, for: repo.path)
        let ref = try await GitWorktrees().create(from: repo, title: "elsewhere")
        await prefs.resolve(ref.worktreePath)
        XCTAssertTrue(prefs.usesWorktrees(ref.worktreePath), "a project opened at one of its worktrees shares the choice")
        let again = WorktreePreferences(defaults: UserDefaults(suiteName: prefsSuite)!)
        XCTAssertTrue(again.usesWorktrees(repo.path), "remembered")
        XCTAssertTrue(again.cleanUpWhenArchived, "clean-up is on by default")
    }

    func testWhenGitCantTheMessageWaitsThenRunsInTheCheckoutIfAsked() async throws {
        // A repository on a detached HEAD has no branch to merge back into.
        sh("git checkout -q --detach")
        await prefs.resolve(repo.path)
        prefs.setUsesWorktrees(true, for: repo.path)
        let vm = codeChat(in: repo)
        XCTAssertTrue(transport.send("Fix the login bug", sessionID: vm.id))
        try await waitUntil("the failure") {
            if case .failed = vm.worktreeSetup { return true }
            return false
        }
        guard case .failed(let reason, _) = vm.worktreeSetup else { return XCTFail() }
        XCTAssertTrue(reason.contains("detached HEAD"), reason)
        XCTAssertTrue(FakeModelServer.seen.isEmpty, "nothing ran anywhere unasked")
        XCTAssertFalse(transport.send("another", sessionID: vm.id), "the waiting message is dealt with first")

        transport.sendInMainCheckout(vm)
        try await waitUntil("the reply") { replied(vm) }
        XCTAssertNil(vm.worktree)
        XCTAssertEqual(vm.cwd, repo.path)
        XCTAssertTrue(vm.entries.contains { $0.message?.role == .user && $0.message?.text == "Fix the login bug" })
    }

    func testEditMessageGivesItBack() async throws {
        let plain = dir.appendingPathComponent("plain", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        // Turned on before git answered (the choice is keyed by the folder until then).
        prefs.setUsesWorktrees(true, for: plain.path)
        let vm = codeChat(in: plain)
        transport.send("Add search", sessionID: vm.id)
        try await waitUntil("the failure") {
            if case .failed = vm.worktreeSetup { return true }
            return false
        }
        transport.cancelWorktreeSend(vm)
        XCTAssertNil(vm.worktreeSetup)
        XCTAssertEqual(vm.returnedDraft, "Add search")
        XCTAssertTrue(FakeModelServer.seen.isEmpty)
    }
}
