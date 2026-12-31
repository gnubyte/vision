import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

// MARK: - Signs of life

/// A running turn's last sign of life, and when its silence is worth saying ("model quiet for 40s", "no activity for
/// 2 min").
@MainActor
final class SessionProgressTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    func testQuietIsMeasuredFromTheLastSignOfLife() {
        let vm = SessionVM(id: "c", title: "Chat", cwd: nil)
        XCTAssertNil(vm.lastProgressAt, "nothing runs, nothing to be quiet about")
        vm.running = true
        XCTAssertNotNil(vm.lastProgressAt, "a run starting is its first sign of life")
        vm.noteProgress(at: start)
        XCTAssertNil(vm.quietFor(now: start.addingTimeInterval(29)))
        XCTAssertEqual(vm.quietFor(now: start.addingTimeInterval(45)), 45)
        vm.noteProgress(at: start.addingTimeInterval(40))
        XCTAssertNil(vm.quietFor(now: start.addingTimeInterval(45)), "a delta resets it")
        vm.running = false
        XCTAssertNil(vm.lastProgressAt)
        XCTAssertNil(vm.quietFor(now: start.addingTimeInterval(1_000)))
        vm.noteProgress(at: start)
        XCTAssertNil(vm.lastProgressAt, "only a running turn records progress")
    }

    func testSilenceThatSomethingElseExplainsIsNotCalledQuiet() {
        let vm = SessionVM(id: "c", title: "Chat", cwd: nil)
        vm.running = true
        vm.noteProgress(at: start)
        let later = start.addingTimeInterval(120)
        XCTAssertNotNil(vm.quietFor(now: later))

        vm.startTool(id: "t1", name: "bash", preview: "make")
        XCTAssertNil(vm.quietFor(now: later), "a tool running says what is happening")
        vm.finishTool(id: "t1", ok: true, summary: "ok", output: nil)
        XCTAssertNotNil(vm.quietFor(now: later))

        vm.pendingGates = [GateVM(id: "g", name: "bash", detail: "rm")]
        XCTAssertNil(vm.quietFor(now: later), "waiting for the user isn't the model being quiet")
        vm.pendingGates = []

        vm.retry = .init(attempt: 1, reason: "timed out", nextAttempt: later)
        XCTAssertNil(vm.quietFor(now: later), "a retry has its own countdown")
        vm.retry = nil

        vm.stopping = true
        XCTAssertNil(vm.quietFor(now: later))
    }

    func testAChatWaitingForAModelSlotIsNotCalledQuiet() {
        let vm = SessionVM(id: "c", title: "Chat", cwd: nil)
        vm.running = true
        vm.noteProgress(at: start)
        // Twenty chats on a server that takes two requests at a time: most of them wait their turn, for minutes.
        vm.activity = SessionVM.modelSlotActivityPrefix + " (3 ahead)…"
        XCTAssertNil(vm.quietFor(now: start.addingTimeInterval(300), threshold: SessionVM.inactiveAfter),
                     "waiting in line for the server isn't the model going quiet")
        vm.activity = nil
        XCTAssertNotNil(vm.quietFor(now: start.addingTimeInterval(300), threshold: SessionVM.inactiveAfter))
    }

    func testActiveAgentsMarksAChatQuietForAMinute() {
        let vm = SessionVM(id: "c", title: "Chat", cwd: nil)
        vm.running = true
        vm.noteProgress(at: start)
        func source(at seconds: TimeInterval) -> ActiveAgentSource {
            ActiveAgentsRegistry.sources(sessions: [vm], queueTask: { nil }, model: { _ in nil },
                                         runningSince: { _, _ in self.start },
                                         now: { self.start.addingTimeInterval(seconds) })[0]
        }
        XCTAssertNil(source(at: 59).quietSince, "under a minute: nothing to say yet")
        XCTAssertEqual(source(at: 61).quietSince, start)

        let agent = ActiveAgents.collect([source(at: 61)])[0]
        XCTAssertEqual(agent.quietSince, start)
        XCTAssertNil(agent.inactivity(now: start.addingTimeInterval(30)))
        XCTAssertEqual(agent.inactivity(now: start.addingTimeInterval(61)), "no activity for 1 min")
        XCTAssertEqual(agent.inactivity(now: start.addingTimeInterval(185)), "no activity for 3 min")
    }

    func testTheClockTicksOnlyWhenAsked() {
        let clock = ProgressClock()
        XCTAssertFalse(clock.isTicking)
        clock.setTicking(true)
        XCTAssertTrue(clock.isTicking)
        clock.setTicking(true)
        XCTAssertTrue(clock.isTicking, "asking twice keeps one timer")
        clock.tick(at: start)
        XCTAssertEqual(clock.now, start)
        clock.setTicking(false)
        XCTAssertFalse(clock.isTicking)
        XCTAssertGreaterThan(clock.now, start, "stopping shows the time once more")
    }
}

// MARK: - Waiting for idle

@MainActor
final class IdleWaitersTests: XCTestCase {
    func testAWaitEndsWhenWokenCancelledOrTimedOut() async throws {
        let waiters = IdleWaiters()

        let woken = Task { await waiters.wait(for: "a", timeout: 30) }
        try await waitUntil { waiters.count == 1 }
        waiters.resumeAll("a")
        await woken.value
        XCTAssertTrue(waiters.isEmpty)

        let cancelled = Task { await waiters.wait(for: "b", timeout: 30) }
        try await waitUntil { waiters.count == 1 }
        cancelled.cancel()
        await cancelled.value
        try await waitUntil { waiters.isEmpty }

        // A wait that ended takes its timeout with it (it used to sleep on for the full 30 s, one per wake-up).
        try await waitUntil { waiters.timers == 0 }

        let started = Date()
        await waiters.wait(for: "c", timeout: 0.05)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "the timeout is a safety net")
        XCTAssertTrue(waiters.isEmpty)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out") }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

// MARK: - The app as a whole

final class AppHealthTests: XCTestCase {
    func testOnlyALongSleepCountsFromTheSleepNotification() {
        let slept = Date(timeIntervalSince1970: 1_000)
        XCTAssertNil(AppHealth.longSleepDuration(sleptAt: nil, wokeAt: slept.addingTimeInterval(3_600)),
                     "a wake without a sleep seen first cuts nothing")
        XCTAssertNil(AppHealth.longSleepDuration(sleptAt: slept, wokeAt: slept.addingTimeInterval(20)))
        XCTAssertEqual(AppHealth.longSleepDuration(sleptAt: slept, wokeAt: slept.addingTimeInterval(1_800)), 1_800)
    }

    func testTheWatchdogReportsAStuckQueueOnceAndHowLongItLasted() {
        let watched = DispatchQueue(label: "watched")
        let hung = expectation(description: "hang reported")
        let recovered = expectation(description: "recovery reported")
        let reports = LockedCount()
        let watchdog = MainThreadWatchdog(threshold: 0.3, interval: 0.05, target: watched, onHang: { blocked in
            XCTAssertGreaterThanOrEqual(blocked, 0.3)
            reports.bump()
            hung.fulfill()
        }, onRecover: { total in
            XCTAssertGreaterThanOrEqual(total, 0.3)
            recovered.fulfill()
        })
        watchdog.start()
        defer { watchdog.stop() }
        watched.async { Thread.sleep(forTimeInterval: 0.8) }
        wait(for: [hung, recovered], timeout: 5, enforceOrder: true)
        XCTAssertEqual(reports.value, 1, "one report per hang, however long it lasts")
    }

    func testDiagnosticReportsAreWrittenAndTheNewestKept() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-diag-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = DiagnosticReportWriter(directory: dir, kept: 3)
        for i in 0..<5 {
            XCTAssertNotNil(writer.write(Data("{\"n\":\(i)}".utf8), at: Date(timeIntervalSince1970: 1_000_000 + Double(i) * 60)))
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(files.count, 3)
        let newest = try String(contentsOf: dir.appendingPathComponent(files.last!), encoding: .utf8)
        XCTAssertEqual(newest, "{\"n\":4}")
    }
}

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func bump() { lock.withLock { count += 1 } }
}

/// A secret store that counts its reads (the composer must not read the Keychain on every redraw).
private final class CountingSecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private var values: [String: String] = [:]
    var readCount: Int { lock.withLock { reads } }
    func read(service: String, account: String) -> String? {
        lock.withLock {
            reads += 1
            return values["\(service)/\(account)"]
        }
    }
    func write(_ value: String?, service: String, account: String) {
        lock.withLock { values["\(service)/\(account)"] = value }
    }
}

// MARK: - The transport end to end

/// Memory and per-chat state over a long day: what an idle chat lets go, what a deleted chat leaves behind, automation
/// runs, memory pressure, a person's thread on retry, and the composer's reads.
@MainActor
final class SessionHealthHostTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var config: AppConfig!
    private var secrets: CountingSecrets!
    private var transport: AppTransport!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-health-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
        FakeModelServer.reset { _, _ in .text("Done.\nGOAL_COMPLETE") }
        defaultsSuite = throwawaySuite("vision-health-tests")
        secrets = CountingSecrets()
        config = AppConfig(defaults: ThrowawayDefaults.open(defaultsSuite), secrets: secrets)
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1", model: "stub-model"))
        config.preset = PermissionPreset.fullAccess.rawValue
        config.computerToolsEnabled = false
        config.chatNaming = .off
        let log = ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true))
        log.writeDelay = 0
        transport = AppTransport(config: config, log: log,
                                 queueFile: dir.appendingPathComponent("task-queue.json"),
                                 skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support")),
                                 vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
        transport.retryPolicy = RetryPolicy(delay: { _ in 0.02 })
        transport.goalErrorBackoff = { _ in 0.02 }
    }

    override func tearDown() async throws {
        transport?.stopAll()
        try? await Task.sleep(nanoseconds: 50_000_000)
        OpenAIClient.protocolClassesForTesting = nil
        transport?.log.flush(wait: true)
        AppTransport.waitForDraftWrites()
        AppTransport.waitForQueueWrites()
        PromptHistoryStore.waitForWrites()
        GoalCheckpointStore.waitForWrites()
        try? FileManager.default.removeItem(at: dir)
        transport = nil
        config = nil
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 15, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func ask(_ text: String, in vm: SessionVM) async throws {
        let before = vm.entries.filter { $0.message?.role == .assistant }.count
        transport.send(text, sessionID: vm.id)
        try await waitUntil("a reply") { vm.entries.filter({ $0.message?.role == .assistant }).count > before && !vm.running }
    }

    /// The transport's stored dictionaries, sets and lists that still mention `id`, by property name (read by
    /// reflection, so a per-chat dictionary added later is checked too).
    private func stateMentioning(_ id: String) -> [String] {
        Mirror(reflecting: transport!).children.compactMap { child -> String? in
            guard let name = child.label else { return nil }
            if let dict = child.value as? [String: Any], dict[id] != nil { return name }
            if let set = child.value as? Set<String>, set.contains(id) { return name }
            if let list = child.value as? [String], list.contains(id) { return name }
            return nil
        }
    }

    private func holds(_ property: String, for id: String) -> Bool {
        stateMentioning(id).contains(property)
    }

    func testADeletedChatLeavesNothingBehind() async throws {
        let vm = transport.newSession(cwd: nil)
        try await ask("hello", in: vm)
        // State that a long chat picks up along the way.
        _ = transport.steeringInbox(for: vm.id)
        transport.rosters[vm.id] = AgentRoster()
        transport.noteOpened(vm)
        transport.saveDraft(vm.id, "half a thought")
        XCTAssertTrue(holds("transcripts", for: vm.id))
        XCTAssertTrue(holds("engines", for: vm.id))

        transport.deleteSession(vm.id)
        AppTransport.waitForDraftWrites()
        try await waitUntil("the draft write to land") { self.stateMentioning(vm.id).isEmpty }
        XCTAssertEqual(stateMentioning(vm.id), [], "every per-chat entry goes with the chat")
    }

    func testAChatDeletedMidTurnLeavesNothingBehind() async throws {
        FakeModelServer.reset { _, _ in .slow(0.4, "Done.") }
        let vm = transport.newSession(cwd: nil)
        transport.send("hello", sessionID: vm.id)
        try await waitUntil("the request at the model") { !FakeModelServer.seen.isEmpty }
        XCTAssertTrue(vm.running)
        transport.deleteSession(vm.id)
        // What the cancelled turn does on its way out (its defer, salvage, naming, steering) mustn't put any of it back.
        try await waitUntil("the turn to end") { !vm.running }
        try await Task.sleep(nanoseconds: 600_000_000)
        AppTransport.waitForDraftWrites()
        XCTAssertEqual(stateMentioning(vm.id), [], "a chat deleted while it worked leaves nothing behind either")
    }

    func testAnArchivedChatLeavesNothingBehindEither() async throws {
        let vm = transport.newSession(cwd: nil)
        try await ask("hello", in: vm)
        _ = transport.steeringInbox(for: vm.id)
        transport.selectedID = nil
        transport.archiveSession(vm.id, reason: "test")
        await transport.archive.pendingWrite?.value
        XCTAssertEqual(stateMentioning(vm.id), [])
    }

    func testReleasingATimelineKeepsTheTranscriptAndTheShieldChips() async throws {
        let vm = transport.newSession(cwd: nil)
        try await ask("first", in: vm)
        try await ask("second", in: vm)
        let answers = vm.entries.filter { $0.message?.role == .assistant }
        XCTAssertEqual(answers.count, 2)
        let report = ShieldReport(route: "stub", counts: [.email: 1])
        vm.masked[answers[1].id] = report
        // A tool card with a picture used to keep the whole timeline in memory for good.
        vm.startTool(id: "shot", name: "screenshot", preview: "")
        vm.finishTool(id: "shot", ok: true, summary: "ok", output: nil)
        vm.attachImages(id: "shot", [Data([1, 2, 3])])
        transport.log.recordItem(vm.id, kind: "tool", text: "ok", toolName: "screenshot", argSummary: "", output: nil, isError: false)
        transport.selectedID = nil

        XCTAssertTrue(transport.releaseTimeline(vm))
        XCTAssertFalse(vm.loaded)
        XCTAssertTrue(vm.entries.isEmpty)
        let transcript = transport.transcriptForTesting(vm.id)
        XCTAssertNotNil(transcript, "the agent keeps exactly what it saw (tool output, pictures), not a replay of the timeline")
        XCTAssertFalse(holds("engines", for: vm.id), "the engine is rebuilt as it was")

        transport.hydrate(vm)
        let reloaded = vm.entries.filter { $0.message?.role == .assistant }
        XCTAssertEqual(reloaded.count, 2)
        XCTAssertEqual(vm.masked[reloaded[1].id], report, "the chip comes back on the same answer")
        XCTAssertNil(vm.masked[reloaded[0].id])
        XCTAssertEqual(transport.transcriptForTesting(vm.id)?.count, transcript?.count, "reopening doesn't replace it")

        // Carrying on works as before.
        try await ask("third", in: vm)
        XCTAssertEqual(vm.entries.filter { $0.message?.role == .assistant }.count, 3)
    }

    func testAnAutomationRunLetsItsMemoryGoWhenItEnds() async throws {
        let automation = Automation(name: "Digest", prompt: "summarize", schedule: .once(at: Date()))
        transport.runAutomation(automation)
        try await waitUntil("the run to end") { self.transport.runningAutomations.isEmpty }
        let vm = try XCTUnwrap(transport.sessions.first { $0.title == "⏰ Digest" })
        XCTAssertFalse(vm.loaded, "its timeline is back on disk")
        XCTAssertFalse(holds("transcripts", for: vm.id))
        XCTAssertFalse(holds("engines", for: vm.id))
        transport.hydrate(vm)
        XCTAssertTrue(vm.entries.contains { $0.message?.role == .assistant }, "and reads back when opened")
    }

    func testOnlyTheNewestAutomationRunsStayInTheSidebar() async {
        let extra = 3
        var made: [SessionVM] = []
        for i in 0..<(AppTransport.automationRunsKept + extra) {
            let vm = transport.newSession(cwd: nil, select: false)
            transport.renameSession(vm.id, to: "⏰ Digest", source: .fixed)
            vm.updatedAt = Date(timeIntervalSince1970: 1_000_000 + Double(i))
            made.append(vm)
        }
        let other = transport.newSession(cwd: nil, select: false)
        transport.renameSession(other.id, to: "⏰ Digest", source: .user)   // renamed by the user: theirs now
        other.updatedAt = .distantPast
        transport.archiveOldAutomationRuns(named: "Digest")

        let left = transport.sessions.filter { $0.title == "⏰ Digest" }
        XCTAssertEqual(left.count, AppTransport.automationRunsKept + 1)
        for old in made.prefix(extra) { XCTAssertFalse(left.contains { $0 === old }, "the oldest runs go to the archive") }
        XCTAssertTrue(left.contains { $0 === other })
        XCTAssertTrue(transport.archive.chats.contains { $0.id == made[0].id }, "where they can be brought back")
        await transport.archive.pendingWrite?.value
    }

    func testALongBacklogOfRunsIsArchivedAFewAtATime() async {
        // An app that ran an automation every 15 minutes for weeks before this cap existed: the first run after the
        // update mustn't archive (and read from disk) hundreds of chats in one go on the main thread.
        let backlog = 40
        var made: [SessionVM] = []
        for i in 0..<(AppTransport.automationRunsKept + backlog) {
            let vm = transport.newSession(cwd: nil, select: false)
            transport.renameSession(vm.id, to: "⏰ Digest", source: .fixed)
            vm.updatedAt = Date(timeIntervalSince1970: 1_000_000 + Double(i))
            made.append(vm)
        }
        transport.archiveOldAutomationRuns(named: "Digest")
        let left = transport.sessions.filter { $0.title == "⏰ Digest" }
        XCTAssertEqual(left.count, AppTransport.automationRunsKept + backlog - AppTransport.automationRunsArchivedPerRun)
        XCTAssertFalse(left.contains { $0 === made[0] }, "the oldest go first")
        XCTAssertTrue(left.contains { $0 === made.last! })
        // Each later run takes a few more, so the backlog drains.
        for _ in 0..<20 { transport.archiveOldAutomationRuns(named: "Digest") }
        XCTAssertEqual(transport.sessions.filter { $0.title == "⏰ Digest" }.count, AppTransport.automationRunsKept)
        await transport.archive.pendingWrite?.value
    }

    func testMemoryPressureLetsIdleChatsGoButNotTheOneOnScreen() async throws {
        let background = transport.newSession(cwd: nil)
        try await ask("hello", in: background)
        let onScreen = transport.newSession(cwd: nil)
        try await ask("hello", in: onScreen)
        XCTAssertEqual(transport.selectedID, onScreen.id)
        transport.log.flush(wait: true)
        let file = transport.log.storedFile(background.id).url
        let before = try Data(contentsOf: file)

        // A chat clicked past (its timeline let go, its transcript kept) gives that up too.
        let clickedPast = transport.newSession(cwd: nil)
        try await ask("hello", in: clickedPast)
        transport.selectedID = onScreen.id
        XCTAssertTrue(transport.releaseTimeline(clickedPast))
        XCTAssertTrue(holds("transcripts", for: clickedPast.id))
        transport.log.flush(wait: true)

        transport.relieveMemoryPressure(critical: false)
        XCTAssertFalse(holds("transcripts", for: clickedPast.id))
        transport.log.flush(wait: true)
        XCTAssertEqual(try Data(contentsOf: file), before, "nothing is re-encoded and rewritten while memory is tight")
        XCTAssertFalse(background.loaded)
        XCTAssertFalse(holds("transcripts", for: background.id))
        XCTAssertTrue(onScreen.loaded, "the chat on screen stays")
        XCTAssertFalse(onScreen.entries.isEmpty)
    }

    func testAPersonsThreadIsNeverMovedToTheMainModelOnRetry() async throws {
        let person = transport.newSession(cwd: nil)
        person.person = GuardianPerson(id: "p1", displayName: "Ann")
        let reroutedPerson = await transport.rerouteForRetry(sessionID: person.id)
        XCTAssertNil(reroutedPerson, "the person's conversation stays with the person")

        // A real run may follow a model swap on its *same* configured server. A pending next-turn route selection is
        // deliberately not such a swap (covered in ActiveAgentsRegistryTests).
        FakeModelServer.reset { _, _ in .slow(5, "done") }
        let chat = transport.newSession(cwd: nil)
        transport.send("keep running", sessionID: chat.id)
        try await waitUntil("the running route") { transport.runningModel(for: chat.id) == "stub-model" }
        FakeModelServer.models = #"{"data":[{"id":"replacement-model","max_model_len":200000}]}"#
        let reroutedChat = await transport.rerouteForRetry(sessionID: chat.id)
        XCTAssertEqual(reroutedChat?.model, "replacement-model")
        transport.stopAll()
    }

    func testTheComposersReadsDontTouchTheKeychain() {
        let before = secrets.readCount
        for _ in 0..<20 {
            _ = transport.contextLimit()
            _ = transport.contextSource()
            _ = transport.activeModelID
            _ = transport.modelInUse(for: "none")
        }
        XCTAssertEqual(secrets.readCount, before, "the model, the window and where it came from need no key")
        XCTAssertEqual(transport.activeModelID, "stub-model")
    }
}
