import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// Run control and lifecycle: automations registered as runs, keeping the Mac awake while anything works, Force Stop
/// and the run token, chats that need the user, the quit question, and what survives a quit (messages sent into a
/// turn, the "interrupted" mark).
@MainActor
final class RunControlTests: XCTestCase {
    private var dir: URL!
    private var transport: AppTransport!
    /// Every automation run record the transport reported: (automation id, status).
    private var records: [(id: String, status: String)] = []
    private var extraTransports: [AppTransport] = []

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-runs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
        FakeModelServer.reset { _, _ in .text("Done.\nGOAL_COMPLETE") }
        records = []
        transport = makeTransport()
        transport.adoptProject(project())
    }

    override func tearDown() async throws {
        for t in [transport] + extraTransports {
            t?.stopAll()
            t?.stopWatchingKeepAwake()
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        OpenAIClient.protocolClassesForTesting = nil
        AppTransport.waitForDraftWrites()
        AppTransport.waitForQueueWrites()
        PromptHistoryStore.waitForWrites()
        transport?.log.flush(wait: true)
        try? FileManager.default.removeItem(at: dir)
        transport = nil
        extraTransports = []
    }

    private func makeTransport() -> AppTransport {
        let config = AppConfig(defaults: UserDefaults(suiteName: throwawaySuite("vision-runs"))!, secrets: MemorySecretStore())
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1", model: "stub-model"))
        config.preset = PermissionPreset.fullAccess.rawValue
        config.computerToolsEnabled = false
        config.chatNaming = .off
        let t = AppTransport(config: config, log: ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true)),
                             queueFile: dir.appendingPathComponent("task-queue.json"),
                             skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support")),
                             vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
        t.retryPolicy = RetryPolicy(delay: { _ in 0.05 })
        t.goalErrorBackoff = { _ in 0.05 }
        t.schedulerRecord = { [weak self] id, status, _, _, _ in self?.records.append((id, status)) }
        return t
    }

    /// A second app on the same folders: what the next launch sees.
    private func relaunch() -> AppTransport {
        transport.log.flush(wait: true)
        AppTransport.waitForDraftWrites()
        PromptHistoryStore.waitForWrites()
        let next = makeTransport()
        extraTransports.append(next)
        return next
    }

    private func project() -> URL {
        let url = dir.appendingPathComponent("main", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 15, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out waiting for: \(what)"); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func texts(_ vm: SessionVM, _ roles: Set<MessageBody.Role>) -> [String] {
        // A finished automation chat lets go of its timeline (see `runAutomation`): read it back from disk first.
        if !vm.loaded { transport.hydrate(vm) }
        return vm.entries.compactMap { e in
            if case .message(let b) = e.kind, roles.contains(b.role) { return b.text }
            return nil
        }
    }

    private func automation(_ prompt: String = "Check the thing") -> Automation {
        Automation(name: "Nightly", prompt: prompt, schedule: .cron(expr: "0 3 * * *", timeZone: "UTC"),
                   projectPath: project().path)
    }

    private func automationChat() throws -> SessionVM {
        try XCTUnwrap(transport.sessions.first { $0.title.hasPrefix("⏰") })
    }

    // MARK: Automations are runs

    func testAnAutomationRunShowsAsRunningAndTheBoxSendsNothingBesideIt() async throws {
        FakeModelServer.reset { _, n in n == 1 ? .slow(3, "late") : .text("Done.\nGOAL_COMPLETE") }
        transport.runAutomation(automation())
        let vm = try automationChat()
        XCTAssertTrue(vm.running, "marked running the moment it starts")
        XCTAssertTrue(transport.anythingRunning)
        try await waitUntil("request in flight") { FakeModelServer.seen.count == 1 }
        XCTAssertFalse(transport.send("me too", sessionID: vm.id), "no second run in the same transcript")
        XCTAssertTrue(texts(vm, [.notice]).contains { $0.contains("still working") })
        XCTAssertFalse(texts(vm, [.user]).contains("me too"))
    }

    func testStopReachesAnAutomationAndItCanRunAgain() async throws {
        FakeModelServer.reset { _, n in n == 1 ? .slow(10, "late") : .text("Done.\nGOAL_COMPLETE") }
        let job = automation()
        transport.runAutomation(job)
        let vm = try automationChat()
        try await waitUntil("request in flight") { FakeModelServer.seen.count == 1 }
        transport.stopSession(vm.id)
        try await waitUntil("stopped") { !vm.running }
        XCTAssertTrue(transport.runningAutomations.isEmpty, "the automation can run again")
        XCTAssertEqual(records.map(\.status), ["stopped"])
        let ledger = transport.promptHistory.records(inChat: vm.id)
        XCTAssertEqual(ledger.map(\.outcome), [.stopped])
        XCTAssertEqual(FakeModelServer.seen.count, 1, "no more rounds after Stop")
    }

    func testStopAllReachesAnAutomation() async throws {
        FakeModelServer.reset { _, _ in .slow(10, "late") }
        transport.runAutomation(automation())
        let vm = try automationChat()
        try await waitUntil("request in flight") { FakeModelServer.seen.count == 1 }
        transport.stopAll()
        try await waitUntil("stopped") { !vm.running && transport.runningAutomations.isEmpty }
    }

    func testDeletingTheChatEndsTheAutomationsRun() async throws {
        FakeModelServer.reset { _, _ in .slow(10, "late") }
        transport.runAutomation(automation())
        let vm = try automationChat()
        try await waitUntil("request in flight") { FakeModelServer.seen.count == 1 }
        transport.deleteSession(vm.id)
        XCTAssertTrue(transport.runningAutomations.isEmpty, "let go of at once")
        XCTAssertEqual(records.map(\.status), ["stopped"])
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(FakeModelServer.seen.count, 1, "no more rounds for a deleted chat")
        XCTAssertEqual(records.count, 1, "recorded once")
    }

    func testAnAutomationsUnansweredPermissionPromptIsDenied() async throws {
        transport.config.preset = PermissionPreset.plan.rawValue   // every command asks
        transport.unattendedGateTimeout = 0.2
        FakeModelServer.reset { seen, _ in
            seen.fresh ? .toolCall("run_shell_command", #"{"command":"echo hi"}"#) : .text("Couldn't run it.\nGOAL_COMPLETE")
        }
        transport.runAutomation(automation())
        let vm = try automationChat()
        try await waitUntil("asked") { !vm.pendingGates.isEmpty }
        try await waitUntil("denied and finished") { !vm.running }
        XCTAssertTrue(texts(vm, [.error]).contains { $0.contains("auto-denied") && $0.contains("automations run unattended") })
        XCTAssertTrue(transport.runningAutomations.isEmpty)
        XCTAssertEqual(records.map(\.status), ["complete"])
    }

    func testAnInteractiveGoalsPermissionPromptWaitsForTheUser() async throws {
        transport.config.preset = PermissionPreset.plan.rawValue
        transport.unattendedGateTimeout = 0.2
        FakeModelServer.reset { seen, _ in
            seen.fresh ? .toolCall("run_shell_command", #"{"command":"echo hi"}"#) : .text("Ran it.\nGOAL_COMPLETE")
        }
        let vm = transport.newSession(cwd: project().path)
        XCTAssertTrue(transport.send("/goal tidy up", sessionID: vm.id))
        try await waitUntil("asked") { !vm.pendingGates.isEmpty }
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertFalse(vm.pendingGates.isEmpty, "the user started it: not denied for them")
        XCTAssertTrue(vm.running)
        transport.answerGate(sessionID: vm.id, gateID: vm.pendingGates[0].id, allow: false)
        try await waitUntil("finished") { !vm.running }
    }

    // MARK: Keeping the Mac awake

    func testWhatKeepsTheMacAwake() {
        XCTAssertTrue(AppTransport.keepsMacAwake(running: true, waitingForPermission: false, subagentsWorking: false, backgroundJobs: 0))
        XCTAssertFalse(AppTransport.keepsMacAwake(running: true, waitingForPermission: true, subagentsWorking: false, backgroundJobs: 0),
                       "a turn only waiting for the user doesn't hold the Mac up for hours")
        XCTAssertTrue(AppTransport.keepsMacAwake(running: true, waitingForPermission: true, subagentsWorking: true, backgroundJobs: 0))
        XCTAssertTrue(AppTransport.keepsMacAwake(running: false, waitingForPermission: false, subagentsWorking: false, backgroundJobs: 1))
        XCTAssertFalse(AppTransport.keepsMacAwake(running: false, waitingForPermission: false, subagentsWorking: false, backgroundJobs: 0))
    }

    func testAnOrdinaryTurnHoldsTheActivityUntilItEnds() async throws {
        transport.watchKeepAwake()
        XCTAssertFalse(transport.isKeepingAwake)
        FakeModelServer.reset { _, _ in .slow(0.5, "Done.") }
        let vm = transport.newSession(cwd: project().path)
        XCTAssertTrue(transport.send("hi", sessionID: vm.id))
        try await waitUntil("running") { vm.running }
        XCTAssertTrue(transport.isKeepingAwake)
        try await waitUntil("finished") { !vm.running }
        try await waitUntil("let go") { !transport.isKeepingAwake }
    }

    func testAnAutomationAndTheQueueHoldTheActivity() async throws {
        transport.watchKeepAwake()
        FakeModelServer.reset { _, _ in .slow(0.4, "Done.\nGOAL_COMPLETE") }
        transport.runAutomation(automation())
        XCTAssertTrue(transport.isKeepingAwake)
        try await waitUntil("automation done") { transport.runningAutomations.isEmpty }
        try await waitUntil("let go") { !transport.isKeepingAwake }

        _ = transport.queueAdd("Task A")
        transport.startQueue()
        XCTAssertTrue(transport.needsToStayAwake, "the queue's loop counts from the start")
        try await waitUntil("held") { transport.isKeepingAwake }
        try await waitUntil("queue done") { !transport.queueRunning && !transport.queueStopping }
        try await waitUntil("let go") { !transport.isKeepingAwake }
    }

    func testATurnWaitingOnlyForPermissionLetsTheMacSleep() async throws {
        transport.config.preset = PermissionPreset.plan.rawValue
        transport.watchKeepAwake()
        FakeModelServer.reset { seen, _ in
            seen.fresh ? .toolCall("run_shell_command", #"{"command":"echo hi"}"#) : .text("Done.")
        }
        let vm = transport.newSession(cwd: project().path)
        XCTAssertTrue(transport.send("run it", sessionID: vm.id))
        try await waitUntil("asked") { !vm.pendingGates.isEmpty }
        try await waitUntil("let go while waiting") { !transport.isKeepingAwake }
        transport.answerGate(sessionID: vm.id, gateID: vm.pendingGates[0].id, allow: false)
        try await waitUntil("finished") { !vm.running }
    }

    // MARK: Force Stop and the run token

    func testForceStopLetsTheChatGoAndTheStaleRunCantClobberTheNextOne() async throws {
        FakeModelServer.reset { _, n in
            n == 1 ? .slow(1, "late answer from the stuck run") : .slow(1, "Fresh answer.")
        }
        let vm = transport.newSession(cwd: project().path)
        XCTAssertTrue(transport.send("first", sessionID: vm.id))
        try await waitUntil("request in flight") { FakeModelServer.seen.count == 1 }
        transport.stopSession(vm.id)
        transport.forceStopSession(vm.id)
        XCTAssertFalse(vm.running, "let go of at once")
        XCTAssertFalse(vm.stopping)
        XCTAssertTrue(texts(vm, [.notice]).contains { $0.hasPrefix("Force-stopped.") })
        // The next message starts at once, while the old run is still unwinding.
        XCTAssertTrue(transport.send("second", sessionID: vm.id))
        try await waitUntil("second request") { FakeModelServer.seen.count == 2 }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(vm.running, "the old run's clean-up left the new run alone")
        XCTAssertFalse(transport.send("third", sessionID: vm.id), "the new run still holds the chat")
        try await waitUntil("finished") { !vm.running }
        let replies = texts(vm, [.assistant])
        XCTAssertTrue(replies.contains("Fresh answer."))
        XCTAssertFalse(replies.contains { $0.contains("stuck run") })
        XCTAssertFalse(texts(vm, [.notice]).contains("Stopped."), "the stale run wrote nothing")
        XCTAssertTrue(FakeModelServer.seen[1].allUserText.contains("first"),
                      "the model's memory was rebuilt from the timeline, the force-stopped prompt included")
    }

    func testForceStopOnAQueueTaskPutsItBackInLine() async throws {
        FakeModelServer.reset { _, _ in .slow(10, "late") }
        let task = transport.queueAdd("Stuck")
        transport.startQueue()
        try await waitUntil("request in flight") { FakeModelServer.seen.count == 1 }
        let chat = try XCTUnwrap(transport.queue.task(task.id)?.sessionID)
        transport.forceStopSession(chat)
        try await waitUntil("queue let go") { !transport.queueRunning && !transport.queueStopping }
        XCTAssertEqual(transport.queue.task(task.id)?.status, .queued)
    }

    func testForceStopOnAnAutomationRecordsItOnce() async throws {
        FakeModelServer.reset { _, _ in .slow(10, "late") }
        transport.runAutomation(automation())
        let vm = try automationChat()
        try await waitUntil("request in flight") { FakeModelServer.seen.count == 1 }
        transport.forceStopSession(vm.id)
        XCTAssertTrue(transport.runningAutomations.isEmpty)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(records.map(\.status), ["stopped"])
    }

    func testAMessageSentAfterForceStopCantBeTakenByTheStuckEngine() async throws {
        FakeModelServer.reset { _, n in n == 1 ? .slow(1, "late answer from the stuck run") : .slow(1, "Fresh answer.") }
        let vm = transport.newSession(cwd: project().path)
        XCTAssertTrue(transport.send("first", sessionID: vm.id))
        try await waitUntil("request in flight") { FakeModelServer.seen.count == 1 }
        // What the stuck run's engine holds on to.
        let stuckInbox = transport.steeringInbox(for: vm.id)
        transport.stopSession(vm.id)
        transport.forceStopSession(vm.id)
        XCTAssertTrue(transport.send("second", sessionID: vm.id))
        try await waitUntil("second request") { FakeModelServer.seen.count == 2 }
        XCTAssertTrue(transport.steer("and the docs", sessionID: vm.id))
        XCTAssertTrue(stuckInbox.deliver().isEmpty, "the old engine can't take a message meant for the new run")
        XCTAssertEqual(transport.steeringInbox(for: vm.id).waitingMessages.map(\.text), ["and the docs"])
        try await waitUntil("finished") { !vm.running }
    }

    func testForceStopBeforeThePromptReachedTheChatPutsItBackInTheBox() async throws {
        let vm = transport.newSession(cwd: project().path)
        let note = MessageAttachment(kind: .file, name: "brief.txt", data: Data("make it blue".utf8))
        XCTAssertTrue(transport.send("first", sessionID: vm.id, attachments: [note]))
        // The run has begun and is getting ready off the main thread (counting the project, keeping the file).
        while !vm.running { await Task.yield() }
        transport.forceStopSession(vm.id)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(texts(vm, [.user]).contains("first"), "the let-go run put nothing in the chat")
        XCTAssertEqual(FakeModelServer.seen.count, 0, "nor asked the model")
        try await waitUntil("back in the box") { vm.returnedDraft?.hasPrefix("first") == true }
        XCTAssertFalse(vm.running)
    }

    func testRunEndResumesEveryWaiterOnce() async {
        let end = RunEnd()
        let first = Task { @MainActor in await end.wait(); return 1 }
        let second = Task { @MainActor in await end.wait(); return 1 }
        await Task.yield(); await Task.yield()
        end.finish()
        end.finish()
        let woke = await first.value + second.value
        XCTAssertEqual(woke, 2, "a second waiter doesn't strand the first")
        await end.wait()   // after the end: returns at once
        XCTAssertTrue(end.isFinished)
    }

    // MARK: Chats that need the user

    func testAttentionRules() {
        XCTAssertTrue(AppTransport.needsAttention(waitingForPermission: true, unseenError: false))
        XCTAssertTrue(AppTransport.needsAttention(waitingForPermission: false, unseenError: true))
        XCTAssertFalse(AppTransport.needsAttention(waitingForPermission: false, unseenError: false))
        XCTAssertNil(AttentionSignal.badge(for: 0))
        XCTAssertEqual(AttentionSignal.badge(for: 3), "3")
        XCTAssertTrue(AttentionSignal.shouldRequestAttention(old: 0, new: 1, appActive: false))
        XCTAssertFalse(AttentionSignal.shouldRequestAttention(old: 0, new: 1, appActive: true))
        XCTAssertFalse(AttentionSignal.shouldRequestAttention(old: 1, new: 2, appActive: false), "once, not per chat")
    }

    func testAnErrorNobodySawAndAPermissionPromptCountUntilSeen() async throws {
        var changes: [(Int, Int)] = []
        transport.onAttentionChanged = { changes.append(($0, $1)) }
        transport.watchAttention()
        FakeModelServer.reset { _, _ in .http(400, #"{"error":"bad request"}"#) }
        let vm = transport.newSession(cwd: project().path, select: false)
        XCTAssertTrue(transport.send("hi", sessionID: vm.id))
        try await waitUntil("failed") { !vm.running && vm.unseenError }
        try await waitUntil("counted") { transport.attentionCount == 1 }
        transport.noteOpened(vm)
        try await waitUntil("seen") { transport.attentionCount == 0 }
        XCTAssertEqual(changes.map(\.0), [0, 1])
        XCTAssertEqual(changes.map(\.1), [1, 0])

        transport.config.preset = PermissionPreset.plan.rawValue
        FakeModelServer.reset { seen, _ in
            seen.fresh ? .toolCall("run_shell_command", #"{"command":"echo hi"}"#) : .text("Done.")
        }
        let asking = transport.newSession(cwd: project().path, select: false)
        XCTAssertTrue(transport.send("run it", sessionID: asking.id))
        try await waitUntil("asked") { transport.attentionCount == 1 }
        transport.answerGate(sessionID: asking.id, gateID: asking.pendingGates[0].id, allow: false)
        try await waitUntil("answered") { transport.attentionCount == 0 }
    }

    func testAnErrorInTheChatTheUserIsLookingAtNeedsNoBadge() async throws {
        transport.userIsLooking = { _ in true }
        FakeModelServer.reset { _, _ in .http(400, #"{"error":"bad request"}"#) }
        let vm = transport.newSession(cwd: project().path)
        XCTAssertTrue(transport.send("hi", sessionID: vm.id))
        try await waitUntil("failed") { !vm.running && !texts(vm, [.error]).isEmpty }
        XCTAssertFalse(vm.unseenError)
    }

    // MARK: Quitting

    func testOnlyAQuitFromTheSystemSkipsTheQuestion() {
        for code in [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart, kAEShowShutdownDialog, kAEShutDown] {
            XCTAssertTrue(QuitGuard.isSystemQuit(reason: OSType(code)))
        }
        XCTAssertFalse(QuitGuard.isSystemQuit(reason: nil), "⌘Q, the Dock, the menu bar")
        XCTAssertFalse(QuitGuard.isSystemQuit(reason: OSType(kAEQuitApplication)))
    }

    func testTheQuitReasonIsReadFromTheQuitEvent() {
        func quitEvent(_ why: NSAppleEventDescriptor?) -> NSAppleEventDescriptor {
            let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEQuitApplication),
                                               targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                               transactionID: AETransactionID(kAnyTransactionID))
            if let why { event.setAttribute(why, forKeyword: AEKeyword(kAEQuitReason)) }
            return event
        }
        XCTAssertNil(QuitGuard.reason(in: nil))
        XCTAssertNil(QuitGuard.reason(in: quitEvent(nil)), "⌘Q carries no reason")
        // loginwindow's logout sends a type code; an enumerated one reads the same.
        let logout = QuitGuard.reason(in: quitEvent(NSAppleEventDescriptor(typeCode: OSType(kAEReallyLogOut))))
        XCTAssertEqual(logout, OSType(kAEReallyLogOut))
        XCTAssertTrue(QuitGuard.isSystemQuit(reason: logout))
        let restart = QuitGuard.reason(in: quitEvent(NSAppleEventDescriptor(enumCode: OSType(kAERestart))))
        XCTAssertTrue(QuitGuard.isSystemQuit(reason: restart))
    }

    func testTheQuitQuestionCountsWhatWouldBeCutOff() {
        XCTAssertNil(QuitGuard.message(chats: 0, backgroundAgents: 0), "nothing working: just quit")
        XCTAssertEqual(QuitGuard.message(chats: 1, backgroundAgents: 0)?.title, "1 chat is working")
        XCTAssertEqual(QuitGuard.message(chats: 3, backgroundAgents: 2)?.title,
                       "3 chats are working and 2 background agents are working")
    }

    func testWorkAtRiskCountsRunningChats() async throws {
        XCTAssertEqual(transport.workAtRisk.chats, 0)
        FakeModelServer.reset { _, _ in .slow(5, "late") }
        let vm = transport.newSession(cwd: project().path)
        XCTAssertTrue(transport.send("hi", sessionID: vm.id))
        try await waitUntil("running") { vm.running }
        XCTAssertEqual(transport.workAtRisk.chats, 1)
        XCTAssertEqual(transport.workAtRisk.backgroundAgents, 0)
    }

    // MARK: What survives a quit

    private func steerFile(_ id: String) -> URL {
        dir.appendingPathComponent("support/drafts/\(id).steer.txt")
    }

    func testAMessageSentIntoATurnIsKeptOnDiskUntilTheAgentReadsIt() async throws {
        FakeModelServer.reset { _, n in n == 1 ? .slow(1, "Working on it.") : .text("Took your note.") }
        let vm = transport.newSession(cwd: project().path)
        XCTAssertTrue(transport.send("start", sessionID: vm.id))
        try await waitUntil("request in flight") { FakeModelServer.seen.count == 1 }
        XCTAssertTrue(transport.steer("also do the docs", sessionID: vm.id))
        try await waitUntil("kept") {
            AppTransport.waitForDraftWrites()
            return (try? String(contentsOf: steerFile(vm.id), encoding: .utf8)) == "also do the docs"
        }
        try await waitUntil("finished") { !vm.running }
        AppTransport.waitForDraftWrites()
        try await Task.sleep(nanoseconds: 100_000_000)
        AppTransport.waitForDraftWrites()
        XCTAssertFalse(FileManager.default.fileExists(atPath: steerFile(vm.id).path), "read or sent: nothing left to keep")
    }

    func testTheNextLaunchMarksATurnTheAppQuitInTheMiddleOf() async throws {
        FakeModelServer.reset { _, _ in .slow(10, "late") }
        let vm = transport.newSession(cwd: project().path)
        XCTAssertTrue(transport.send("long job", sessionID: vm.id))
        try await waitUntil("request in flight") { FakeModelServer.seen.count == 1 }
        XCTAssertNotNil(transport.log.session(vm.id)?.turnStartedAt, "marked while it works")
        XCTAssertTrue(transport.steer("and the tests", sessionID: vm.id))
        try await waitUntil("kept") {
            AppTransport.waitForDraftWrites()
            return FileManager.default.fileExists(atPath: steerFile(vm.id).path)
        }

        let next = relaunch()
        let chat = try XCTUnwrap(next.sessions.first { $0.id == vm.id })
        next.hydrate(chat)
        let notices = texts(chat, [.notice])
        XCTAssertTrue(notices.contains { $0.hasPrefix("Interrupted:") && $0.contains("continue") && $0.contains("back in the box") },
                      "\(notices)")
        XCTAssertNil(next.log.session(vm.id)?.turnStartedAt, "said once")
        XCTAssertEqual(next.savedDraft(vm.id), "and the tests", "the unread message is back in the box")
        XCTAssertEqual(next.promptHistory.records(inChat: vm.id).map(\.outcome), [.stopped],
                       "not \"working…\" forever")
    }

    func testATurnThatEndsClearsItsMark() async throws {
        let vm = transport.newSession(cwd: project().path)
        XCTAssertTrue(transport.send("hi", sessionID: vm.id))
        try await waitUntil("finished") { !vm.running && !texts(vm, [.assistant]).isEmpty }
        XCTAssertNil(transport.log.session(vm.id)?.turnStartedAt)
        let next = relaunch()
        let chat = try XCTUnwrap(next.sessions.first { $0.id == vm.id })
        next.hydrate(chat)
        XCTAssertFalse(texts(chat, [.notice]).contains { $0.hasPrefix("Interrupted:") })
    }
}
