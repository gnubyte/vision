import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// `/goal-resume` end to end against the fake model server: a goal saves its progress every round, a Stop
/// keeps it, a relaunch reads it back, and resuming tells the model what was already done. Plus the
/// auto-merge hook after a finished turn in a worktree chat.
@MainActor
final class GoalResumeHostTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var config: AppConfig!
    private var transport: AppTransport!
    private var support: URL { dir.appendingPathComponent("support", isDirectory: true) }

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-goal-resume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
        FakeModelServer.reset { _, _ in .text("Working on it.") }
        defaultsSuite = ThrowawayDefaults.suiteName("vision-goal-resume")
        config = AppConfig(defaults: UserDefaults(suiteName: defaultsSuite)!, secrets: MemorySecretStore())
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1", model: "stub-model"))
        config.preset = PermissionPreset.workspaceWrite.rawValue
        config.computerToolsEnabled = false
        transport = makeTransport()
    }

    private func makeTransport() -> AppTransport {
        let made = AppTransport(config: config, log: ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true)),
                                queueFile: dir.appendingPathComponent("task-queue.json"),
                                skillLocations: SkillLocations(home: dir, appSupport: support),
                                vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
        made.retryPolicy = RetryPolicy(delay: { _ in 0.02 })
        made.goalErrorBackoff = { _ in 0.02 }
        return made
    }

    override func tearDown() async throws {
        transport?.stopAll()
        try? await Task.sleep(nanoseconds: 50_000_000)
        OpenAIClient.protocolClassesForTesting = nil
        if let defaultsSuite { ThrowawayDefaults.remove(defaultsSuite) }
        PromptHistoryStore.waitForWrites()  // a prompt-history write still queued would put the folder back
        try? FileManager.default.removeItem(at: dir)
        transport = nil
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 15, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testAStoppedGoalResumesWhereItLeftOff() async throws {
        let vm = transport.newSession(cwd: nil)
        transport.send("/goal tidy the docs", sessionID: vm.id)
        try await waitUntil("two rounds") { (vm.goalCheckpoint?.roundsDone ?? 0) >= 2 }
        transport.stopSession(vm.id)
        try await waitUntil("the stop") { !vm.running }

        // The progress is on disk, marked stopped, and the banner can offer it.
        transport.goalCheckpoints.flush()
        let saved = try XCTUnwrap(transport.goalCheckpoints.load(vm.id))
        XCTAssertEqual(saved.goal, "tidy the docs")
        XCTAssertEqual(saved.status, .stopped)
        XCTAssertGreaterThanOrEqual(saved.roundsDone, 2)
        XCTAssertEqual(saved.lastSummary, "Working on it.")
        XCTAssertEqual(vm.goalCheckpoint?.status, .stopped)

        FakeModelServer.reset { _, _ in .text("All tidy.\nGOAL_COMPLETE") }
        transport.send("/goal-resume", sessionID: vm.id)
        try await waitUntil("the resumed goal to finish") { !vm.running && vm.goalCheckpoint == nil && !FakeModelServer.seen.isEmpty }
        let kickoff = try XCTUnwrap(FakeModelServer.seen.first?.lastUser)
        XCTAssertTrue(kickoff.contains("[Resuming]"))
        XCTAssertTrue(kickoff.contains("WHERE YOU LEFT OFF"))
        XCTAssertTrue(kickoff.contains("the user stopped it"))
        XCTAssertTrue(kickoff.contains("Working on it."))
        // Completed: nothing left to resume.
        transport.goalCheckpoints.flush()
        XCTAssertNil(transport.goalCheckpoints.load(vm.id))
        XCTAssertNil(vm.lastGoal)
    }

    func testACheckpointLeftByACrashIsPickedUpAfterARelaunch() async throws {
        let vm = transport.newSession(cwd: nil)
        let id = vm.id
        // What a goal mid-round leaves behind when the app dies.
        transport.goalCheckpoints.save(GoalCheckpoint(chatID: id, goal: "port the tests", roundsDone: 3,
                                                      steps: [.init(content: "port unit tests", done: true),
                                                              .init(content: "port UI tests", done: false)],
                                                      status: .running))
        transport.goalCheckpoints.flush()
        transport.log.flush(wait: true)

        transport = makeTransport()
        let reopened = try XCTUnwrap(transport.sessions.first { $0.id == id })
        try await waitUntil("the checkpoint to load") { reopened.goalCheckpoint != nil }
        XCTAssertEqual(reopened.lastGoal, "port the tests")
        XCTAssertEqual(reopened.goalCheckpoint?.progressLine, "Interrupted after 3 rounds · 1 of 2 steps done")

        FakeModelServer.reset { _, _ in .text("Ported.\nGOAL_COMPLETE") }
        transport.send("/goal-resume", sessionID: id)
        try await waitUntil("the resumed goal to finish") { !reopened.running && reopened.goalCheckpoint == nil && !FakeModelServer.seen.isEmpty }
        let kickoff = try XCTUnwrap(FakeModelServer.seen.first?.lastUser)
        XCTAssertTrue(kickoff.contains("quit or crashed"))
        XCTAssertTrue(kickoff.contains("[x] port unit tests"))
        XCTAssertTrue(kickoff.contains("[ ] port UI tests"))
        XCTAssertTrue(reopened.entries.contains { $0.message?.text.hasPrefix("✅ Goal complete after 4 rounds") == true },
                      "the round count carries on from the checkpoint")
    }

    func testGoalResumeWithNothingToResumeSaysSo() async throws {
        let vm = transport.newSession(cwd: nil)
        transport.send("/goal-resume", sessionID: vm.id)
        XCTAssertTrue(vm.entries.last?.message?.text.contains("no unfinished goal") ?? false)
        XCTAssertFalse(vm.running)
    }

    func testAFinishedTurnAutoMergesAWorktreeChat() async throws {
        let repo = dir.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let real = URL(fileURLWithPath: realpath(repo.path, nil).map { String(cString: $0) } ?? repo.path, isDirectory: true)
        func sh(_ command: String, in folder: URL) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            process.currentDirectoryURL = folder
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }
        sh("git init -q -b main && git config user.email t@example.com && git config user.name T && git config commit.gpgsign false"
           + " && echo hi > README.md && git add -A && git commit -qm first", in: real)
        let vm = try await transport.newWorktreeSession(project: real, title: "Auto")
        let tree = URL(fileURLWithPath: try XCTUnwrap(vm.worktree?.worktreePath))
        sh("echo new > feature.txt && git add -A && git commit -qm feature", in: tree)

        // Off: a finished turn leaves main alone.
        FakeModelServer.reset { _, _ in .text("Done.") }
        transport.send("hello", sessionID: vm.id)
        try await waitUntil("the reply") { !vm.running && vm.entries.contains { $0.message?.text == "Done." } }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: real.appendingPathComponent("feature.txt").path))

        // On: stored with the chat, and the next finished turn merges.
        transport.setAutoMerge(true, in: vm)
        XCTAssertEqual(transport.log.session(vm.id)?.worktree?.autoMerge, true)
        // One that stopped short of what it said it would do isn't finished.
        FakeModelServer.reset { _, _ in .text("Let me look at the project first:") }
        transport.send("carry on", sessionID: vm.id)
        try await waitUntil("the stop") {
            !vm.running && vm.entries.contains { $0.message?.text.contains("but didn't do it") == true }
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: real.appendingPathComponent("feature.txt").path))
        FakeModelServer.reset { _, _ in .text("Done.") }
        transport.send("again", sessionID: vm.id)
        try await waitUntil("the merge notice") { vm.entries.contains { $0.message?.text.contains("Auto-merge: fast-forwarded") == true } }
        XCTAssertTrue(FileManager.default.fileExists(atPath: real.appendingPathComponent("feature.txt").path))
    }
}
