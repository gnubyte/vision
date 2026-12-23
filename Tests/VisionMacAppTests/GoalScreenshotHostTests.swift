import XCTest
import AppKit
import SwiftUI
@testable import VisionMacApp
@testable import VisionHarnessCore

/// The picture of a finished goal, end to end against the fake model server: when it is offered, the turn that takes
/// it, the pictures kept in the chat, and the popup's size. And the turn cap: none unless the user sets one. (The
/// pictures a chat shows by itself: WorkPicturesHostTests.)
@MainActor
final class GoalScreenshotHostTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var config: AppConfig!
    private var transport: AppTransport!
    private var project: URL { dir.appendingPathComponent("site", isDirectory: true) }

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
        FakeModelServer.reset { _, _ in .text("Hello.") }
        defaultsSuite = ThrowawayDefaults.suiteName("vision-shots-tests")
        config = AppConfig(defaults: UserDefaults(suiteName: defaultsSuite)!, secrets: MemorySecretStore())
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1", model: "stub-model"))
        config.preset = PermissionPreset.workspaceWrite.rawValue
        config.chatNaming = .off
        config.gitAutoSync = false
        transport = makeTransport()
    }

    private func makeTransport() -> AppTransport {
        let made = AppTransport(config: config, log: ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true)),
                                queueFile: dir.appendingPathComponent("task-queue.json"),
                                skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support", isDirectory: true)),
                                vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
        made.retryPolicy = RetryPolicy(delay: { _ in 0.02 })
        made.goalErrorBackoff = { _ in 0.02 }
        made.mayRecordScreen = { false }   // whatever the Mac these run on allows
        made.mayPressKeys = { false }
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
        config = nil
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func notes(_ vm: SessionVM) -> String {
        vm.entries.compactMap { $0.message.flatMap { $0.role == .notice || $0.role == .error ? $0.text : nil } }.joined(separator: "\n")
    }

    private func png(_ width: Int = 40, _ height: Int = 30) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }

    /// Runs a goal that writes `file` and finishes.
    private func finishGoal(_ goal: String, writing file: String, in vm: SessionVM) async throws {
        FakeModelServer.reset { seen, _ in
            seen.messages.last?["role"] == "tool" ? .text("Made it.\nGOAL_COMPLETE")
                : .toolCall("write_file", #"{"file_path":"\#(file)","content":"hello"}"#)
        }
        transport.send("/goal \(goal)", sessionID: vm.id)
        try await waitUntil("the goal to finish") { !vm.running && notes(vm).contains("✅ Goal complete") }
    }

    /// Runs a goal whose agent makes these calls, one after the other, and finishes.
    private func finishGoal(_ goal: String, calling calls: [(tool: String, arguments: String)], in vm: SessionVM) async throws {
        FakeModelServer.reset { seen, _ in
            let done = seen.messages.filter { $0["role"] == "tool" }.count
            return done < calls.count ? .toolCall(calls[done].tool, calls[done].arguments) : .text("Made it.\nGOAL_COMPLETE")
        }
        transport.send("/goal \(goal)", sessionID: vm.id)
        try await waitUntil("the goal to finish") { !vm.running && notes(vm).contains("✅ Goal complete") }
    }

    /// The offer is worked out after the goal ends: give it time to not appear.
    private func settle() async throws { try await Task.sleep(nanoseconds: 300_000_000) }

    // MARK: The offer

    func testAGoalWithSomethingToSeeOffersAScreenshot() async throws {
        let vm = transport.newSession(cwd: project.path)
        try await finishGoal("say hello on the front page", writing: "index.html", in: vm)
        try await waitUntil("the offer") { vm.screenshotOffer != nil }
        XCTAssertEqual(vm.screenshotOffer?.goal, "say hello on the front page")
        XCTAssertEqual(vm.screenshotOffer?.reason, .files(["index.html"]))
        XCTAssertFalse(vm.entries.contains { $0.shots != nil }, "nothing is taken until the user says so")

        // Not Now.
        transport.dismissScreenshotOffer(vm)
        XCTAssertNil(vm.screenshotOffer)
        XCTAssertFalse(transport.takeGoalScreenshot(vm), "nothing left to take")
    }

    func testAGoalWithNothingToSeeOffersNothing() async throws {
        let vm = transport.newSession(cwd: project.path)
        try await finishGoal("tidy the notes", writing: "notes.txt", in: vm)
        try await settle()
        XCTAssertNil(vm.screenshotOffer)
    }

    func testTheOfferCanBeTurnedOff() async throws {
        config.workPictures = .off
        let vm = transport.newSession(cwd: project.path)
        try await finishGoal("say hello on the front page", writing: "index.html", in: vm)
        try await settle()
        XCTAssertNil(vm.screenshotOffer)
    }

    func testTheNextMessageDropsTheOffer() async throws {
        let vm = transport.newSession(cwd: project.path)
        try await finishGoal("say hello on the front page", writing: "index.html", in: vm)
        try await waitUntil("the offer") { vm.screenshotOffer != nil }
        FakeModelServer.reset { _, _ in .text("Sure.") }
        transport.send("thanks, now the footer", sessionID: vm.id)
        try await waitUntil("the reply") { !vm.running && vm.entries.contains { $0.message?.text == "Sure." } }
        XCTAssertNil(vm.screenshotOffer)
    }

    func testAQueueTaskOffersOneInItsChat() async throws {
        transport.adoptProject(project)
        config.preset = PermissionPreset.fullAccess.rawValue
        FakeModelServer.reset { seen, _ in
            seen.messages.last?["role"] == "tool" ? .text("Made it.\nGOAL_COMPLETE")
                : .toolCall("write_file", #"{"file_path":"page.html","content":"hello"}"#)
        }
        transport.queueAdd("Say hello on the front page")
        transport.startQueue()
        try await waitUntil("the queue") { !transport.queueRunning }
        try await waitUntil("the offer") { transport.sessions.contains { $0.screenshotOffer != nil } }
    }

    func testAResumedGoalCountsWhatItDidBeforeItWasStopped() async throws {
        let vm = transport.newSession(cwd: project.path)
        FakeModelServer.reset { seen, _ in
            seen.messages.last?["role"] == "tool" ? .slow(10, "too late")
                : .toolCall("write_file", #"{"file_path":"index.html","content":"hello"}"#)
        }
        transport.send("/goal say hello on the front page", sessionID: vm.id)
        try await waitUntil("the page") { FakeModelServer.seen.count >= 2 && !vm.fileEdits.isEmpty }
        transport.stopSession(vm.id)
        try await waitUntil("the stop") { !vm.running && vm.goalCheckpoint != nil }
        try await settle()
        XCTAssertNil(vm.screenshotOffer, "not finished yet")
        FakeModelServer.reset { _, _ in .text("It was all there already.\nGOAL_COMPLETE") }
        transport.send("/goal-resume", sessionID: vm.id)
        try await waitUntil("the offer") { !vm.running && vm.screenshotOffer != nil }
        XCTAssertEqual(vm.screenshotOffer?.reason, .files(["index.html"]))
    }

    func testAProjectInAFolderCalledTestIsAProjectLikeAnyOther() async throws {
        config.preset = PermissionPreset.fullAccess.rawValue
        let work = dir.appendingPathComponent("test", isDirectory: true)
        let added = dir.appendingPathComponent("spec", isDirectory: true)
        for folder in [work, added] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let vm = transport.newSession(cwd: work.path)
        vm.additionalFolders = [added.path]
        try await finishGoal("tidy the notes", calling: [
            ("write_file", #"{"file_path":"style.css","content":"a {}"}"#),
            ("write_file", #"{"file_path":"\#(added.path)/other.css","content":"a {}"}"#),
        ], in: vm)
        try await waitUntil("the offer") { vm.screenshotOffer != nil }
        XCTAssertEqual(vm.screenshotOffer?.reason, .files(["style.css", "other.css"]))
    }

    func testAFileMadeAndDeletedAgainIsNothingToSee() async throws {
        config.preset = PermissionPreset.fullAccess.rawValue
        let vm = transport.newSession(cwd: project.path)
        try await finishGoal("tidy the notes", calling: [
            ("write_file", #"{"file_path":"draft.html","content":"hello"}"#),
            ("run_shell_command", #"{"command":"rm draft.html"}"#),
        ], in: vm)
        XCTAssertEqual(vm.fileEdits.map(\.edit.operation), [.created, .deleted])
        try await settle()
        XCTAssertNil(vm.screenshotOffer)
    }

    func testWhatACommandMadeIsOfferedAfterWhatTheAgentWroteItself() async throws {
        config.preset = PermissionPreset.fullAccess.rawValue
        // Nothing in the command says what the script draws. (A picture that was there before isn't the goal's.)
        try "echo drawn > chart.png".write(to: project.appendingPathComponent("draw.sh"), atomically: true, encoding: .utf8)
        try png().write(to: project.appendingPathComponent("old.png"))
        let vm = transport.newSession(cwd: project.path)
        try await finishGoal("tidy the notes", calling: [
            ("write_file", #"{"file_path":"style.css","content":"a {}"}"#),
            ("run_shell_command", #"{"command":"sh draw.sh"}"#),
        ], in: vm)
        try await waitUntil("the offer") { vm.screenshotOffer != nil }
        XCTAssertEqual(vm.screenshotOffer?.reason, .files(["style.css", "chart.png"]))
    }

    func testAPictureTheGoalDrewAndLookedAtCountsAndAMockUpItWasGivenDoesNot() async throws {
        config.preset = PermissionPreset.fullAccess.rawValue
        config.workPictures = .ask   // (by itself, the chat would show the one it drew)
        try png().write(to: project.appendingPathComponent("mockup.png"))
        let given = transport.newSession(cwd: project.path)
        try await finishGoal("tidy the notes", calling: [("view_image", #"{"file_path":"mockup.png"}"#)], in: given)
        try await settle()
        XCTAssertNil(given.screenshotOffer)

        // (A build folder is left out when the project is searched for new files.)
        try "mkdir -p build\ncat mockup.png > build/render.png"
            .write(to: project.appendingPathComponent("render.sh"), atomically: true, encoding: .utf8)
        let vm = transport.newSession(cwd: project.path)
        try await finishGoal("tidy the notes", calling: [
            ("run_shell_command", #"{"command":"sh render.sh"}"#),
            ("view_image", #"{"file_path":"build/render.png"}"#),
        ], in: vm)
        try await waitUntil("the offer") { vm.screenshotOffer != nil }
        XCTAssertEqual(vm.screenshotOffer?.reason, .files(["render.png"]))
    }

    func testAChatWithoutAProjectCountsWhatItsCommandsWrote() async throws {
        config.preset = PermissionPreset.fullAccess.rawValue
        let vm = transport.newSession(cwd: nil)
        try await finishGoal("tidy the notes", calling: [
            ("run_shell_command", #"{"command":"echo 'import pygame' > ball.py"}"#),
        ], in: vm)
        // The whole path, so that the file can be read (and opened from the panel, which shows it by its short name).
        let written = transport.scratchFolder(for: vm).appendingPathComponent("ball.py").path
        XCTAssertEqual(vm.fileEdits.map(\.edit.path), [written])
        XCTAssertEqual(FileEdits.displayPath(written, root: ChangedFilesPanel.root(of: vm, in: transport)), "ball.py")
        try await waitUntil("the offer") { vm.screenshotOffer != nil }
        XCTAssertEqual(vm.screenshotOffer?.reason, .files(["ball.py"]))
    }

    func testWhatASubagentChangedIsOffered() async throws {
        config.preset = PermissionPreset.fullAccess.rawValue
        FakeModelServer.reset { seen, _ in
            let working = seen.messages.last?["role"] == "tool"
            if seen.messages.first?["content"]?.hasPrefix("You are a focused subagent") == true {
                return working ? .text("Restyled it.") : .toolCall("write_file", #"{"file_path":"style.css","content":"a {}"}"#)
            }
            return working ? .text("Made it.\nGOAL_COMPLETE")
                : .toolCall("agent", #"{"description":"restyle","prompt":"Restyle it"}"#)
        }
        let vm = transport.newSession(cwd: project.path)
        transport.send("/goal tidy the notes", sessionID: vm.id)
        try await waitUntil("the offer") { !vm.running && vm.screenshotOffer != nil }
        XCTAssertEqual(vm.screenshotOffer?.reason, .files(["style.css"]))
    }

    func testAQueueTaskAnsweredAndResumedOffersWhatItDidBefore() async throws {
        transport.adoptProject(project)
        config.preset = PermissionPreset.fullAccess.rawValue
        // There before the task, which only looks at it.
        let old = project.appendingPathComponent("old.png")
        try png().write(to: old)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3_600)], ofItemAtPath: old.path)
        FakeModelServer.reset { seen, _ in
            switch seen.messages.filter({ $0["role"] == "tool" }).count {
            case 0: return .toolCall("write_file", #"{"file_path":"style.css","content":"a {}"}"#)
            case 1:
                if seen.lastUser.hasPrefix("[Resuming]") { return .toolCall("view_image", #"{"file_path":"old.png"}"#) }
                return .text(seen.lastUser == "Blue." ? "Thanks." : "GOAL_BLOCKED: which colour?")
            default: return .text("Made it.\nGOAL_COMPLETE")
            }
        }
        let task = transport.queueAdd("Tidy the notes")
        transport.startQueue()
        try await waitUntil("the question") { !transport.queueRunning && transport.queue.task(task.id)?.status == .blocked }
        let vm = try XCTUnwrap(transport.sessions.first { $0.id == transport.queue.task(task.id)?.sessionID })
        transport.send("Blue.", sessionID: vm.id)
        try await waitUntil("the reply") { !vm.running && vm.entries.contains { $0.message?.text == "Thanks." } }
        XCTAssertNil(vm.screenshotOffer, "not finished yet")
        transport.resumeTask(task.id)
        try await waitUntil("the offer") { !transport.queueRunning && vm.screenshotOffer != nil }
        XCTAssertEqual(vm.screenshotOffer?.reason, .files(["style.css"]))
    }

    func testAQueueTaskPickedBackUpDoesNotCountEverythingInItsFolder() async throws {
        try png().write(to: project.appendingPathComponent("old.png"))
        let vm = transport.newSession(cwd: project.path)
        transport.send("hello", sessionID: vm.id)
        try await waitUntil("the reply") { !vm.running && vm.entries.contains { $0.message?.text == "Hello." } }
        // Resumed, it doesn't know when it first began.
        transport.offerGoalScreenshot(vm, goal: "tidy the notes", since: .distantPast, generation: vm.runGeneration)
        try await settle()
        XCTAssertNil(vm.screenshotOffer)
        // When it does, what was made since then counts.
        transport.offerGoalScreenshot(vm, goal: "tidy the notes", since: Date().addingTimeInterval(-3_600),
                                      generation: vm.runGeneration)
        try await waitUntil("the offer") { vm.screenshotOffer != nil }
        XCTAssertEqual(vm.screenshotOffer?.reason, .files(["old.png"]))
    }

    func testTheOfferOutlivesTheChatCarryingOnByItself() async throws {
        config.preset = PermissionPreset.fullAccess.rawValue
        FakeModelServer.reset { seen, _ in
            if seen.messages.first?["content"]?.hasPrefix("You are a focused subagent") == true {
                return .slow(1, "Three places.")
            }
            if seen.lastUser.contains("Your background agents finished") { return .text("Noted the three places.") }
            switch seen.messages.filter({ $0["role"] == "tool" }).count {
            case 0: return .toolCall("write_file", #"{"file_path":"index.html","content":"hello"}"#)
            case 1: return .toolCall("agent", #"{"description":"look","prompt":"Look around","run_in_background":true}"#)
            default: return .text("Made it.\nGOAL_COMPLETE")
            }
        }
        let began = Date()
        let vm = transport.newSession(cwd: project.path)
        transport.send("/goal say hello on the front page", sessionID: vm.id)
        try await waitUntil("the chat to carry on") {
            !vm.running && vm.entries.contains { $0.message?.text == "Noted the three places." }
        }
        try await waitUntil("the offer") { vm.screenshotOffer != nil }

        // Also when it is worked out only after the chat has begun to carry on.
        let goalRun = vm.runGeneration - 1
        transport.dismissScreenshotOffer(vm)
        transport.offerGoalScreenshot(vm, goal: "say hello on the front page", since: began, generation: goalRun)
        try await waitUntil("the late offer") { vm.screenshotOffer != nil }

        // Once the user has asked for something else it has passed.
        FakeModelServer.reset { _, _ in .text("Sure.") }
        transport.send("thanks, now the footer", sessionID: vm.id)
        try await waitUntil("the reply") { !vm.running && vm.entries.contains { $0.message?.text == "Sure." } }
        XCTAssertNil(vm.screenshotOffer)
        transport.offerGoalScreenshot(vm, goal: "say hello on the front page", since: began, generation: goalRun)
        try await settle()
        XCTAssertNil(vm.screenshotOffer)
    }

    func testAPageMadeOnlyAfterTheVerdictIsOfferedToo() async throws {
        config.preset = PermissionPreset.fullAccess.rawValue
        let page = #"{"file_path":"signup.html","content":"hello"}"#
        // By a background agent that was still working when the model called the goal finished, or by the chat itself
        // with what the agent found.
        for byTheAgent in [true, false] {
            FakeModelServer.reset { seen, _ in
                if seen.messages.first?["content"]?.hasPrefix("You are a focused subagent") == true {
                    guard byTheAgent else { return .slow(1, "The last field was missing.") }
                    // (Not before the verdict is in.)
                    switch seen.messages.filter({ $0["role"] == "tool" }).count {
                    case 0: return .toolCall("run_shell_command", #"{"command":"sleep 1"}"#)
                    case 1: return .toolCall("write_file", page)
                    default: return .text("The last field was missing.")
                    }
                }
                if seen.allUserText.contains("Your background agents finished") {
                    return byTheAgent || !seen.fresh ? .text("Noted.") : .toolCall("write_file", page)
                }
                return seen.fresh ? .toolCall("agent", #"{"description":"rest","prompt":"The rest","run_in_background":true}"#)
                    : .text("The rest is under way.\nGOAL_COMPLETE")
            }
            let vm = transport.newSession(cwd: project.path)
            transport.send("/goal finish the accounts work", sessionID: vm.id)
            try await waitUntil("the verdict") { !vm.running && notes(vm).contains("✅ Goal complete") }
            XCTAssertNil(vm.screenshotOffer)
            try await waitUntil("the chat to carry on") {
                !vm.running && vm.entries.contains { $0.message?.text == "Noted." }
            }
            try await waitUntil("the offer") { vm.screenshotOffer != nil }
            XCTAssertEqual(vm.screenshotOffer?.goal, "finish the accounts work")

            // Not Now is an answer: what comes later doesn't ask again.
            transport.dismissScreenshotOffer(vm)
            transport.reconsiderGoalScreenshot(vm, searchingSince: .distantPast)
            try await settle()
            XCTAssertNil(vm.screenshotOffer)
            try FileManager.default.removeItem(at: project.appendingPathComponent("signup.html"))
        }
    }

    func testAMessageSentWhileTheChatCarriesOnByItselfDropsTheOffer() async throws {
        config.preset = PermissionPreset.fullAccess.rawValue
        FakeModelServer.reset { seen, _ in
            if seen.messages.first?["content"]?.hasPrefix("You are a focused subagent") == true {
                return .slow(1, "Three places.")
            }
            if seen.allUserText.contains("now the footer") { return .text("The footer too.") }
            if seen.lastUser.contains("Your background agents finished") { return .slow(2, "Noted the three places.") }
            switch seen.messages.filter({ $0["role"] == "tool" }).count {
            case 0: return .toolCall("write_file", #"{"file_path":"index.html","content":"hello"}"#)
            case 1: return .toolCall("agent", #"{"description":"look","prompt":"Look around","run_in_background":true}"#)
            default: return .text("Made it.\nGOAL_COMPLETE")
            }
        }
        let began = Date()
        let vm = transport.newSession(cwd: project.path)
        transport.send("/goal say hello on the front page", sessionID: vm.id)
        try await waitUntil("the chat to carry on") {
            vm.running && vm.screenshotOffer != nil && vm.entries.contains {
                $0.message?.role == .user && $0.message?.text.hasPrefix("🤖 Background agents finished") == true
            }
        }
        let goalRun = vm.runGeneration - 1
        XCTAssertTrue(transport.steer("thanks, now the footer", sessionID: vm.id))
        XCTAssertNil(vm.screenshotOffer)
        try await waitUntil("the reply") { !vm.running && vm.entries.contains { $0.message?.text == "The footer too." } }
        XCTAssertNil(vm.screenshotOffer)
        // Nor when it is worked out only now.
        transport.offerGoalScreenshot(vm, goal: "say hello on the front page", since: began, generation: goalRun)
        try await settle()
        XCTAssertNil(vm.screenshotOffer)
    }

    func testCompactingKeepsTheOffer() async throws {
        let vm = transport.newSession(cwd: project.path)
        try await finishGoal("say hello on the front page", writing: "index.html", in: vm)
        try await waitUntil("the offer") { vm.screenshotOffer != nil }
        FakeModelServer.reset { _, _ in .text("The front page says hello.") }
        transport.send("/compact", sessionID: vm.id)
        try await waitUntil("the summary") { !vm.running && notes(vm).contains("Compacted ") }
        XCTAssertEqual(vm.screenshotOffer?.reason, .files(["index.html"]))
    }

    func testForceStopDropsALateOffer() async throws {
        FakeModelServer.reset { seen, _ in
            seen.messages.last?["role"] == "tool" ? .slow(10, "too late")
                : .toolCall("write_file", #"{"file_path":"index.html","content":"hello"}"#)
        }
        let began = Date()
        let vm = transport.newSession(cwd: project.path)
        transport.send("/goal say hello on the front page", sessionID: vm.id)
        try await waitUntil("the page") { FakeModelServer.seen.count >= 2 && !vm.fileEdits.isEmpty }
        let letGo = vm.runGeneration
        transport.forceStopSession(vm.id)
        XCTAssertFalse(vm.running)
        transport.offerGoalScreenshot(vm, goal: "say hello on the front page", since: began, generation: letGo)
        try await settle()
        XCTAssertNil(vm.screenshotOffer)
        // (Only because of the run it is for: the page itself is something to offer.)
        transport.offerGoalScreenshot(vm, goal: "say hello on the front page", since: began, generation: vm.runGeneration)
        try await waitUntil("the offer") { vm.screenshotOffer != nil }
    }

    // MARK: Taking it

    func testTheScreenshotIsTakenShownAndKept() async throws {
        let picture = png(2400, 1500)   // larger than the copy the model gets
        try picture.write(to: project.appendingPathComponent("page.png"))
        let vm = transport.newSession(cwd: project.path)
        try await finishGoal("say hello on the front page", writing: "index.html", in: vm)
        try await waitUntil("the offer") { vm.screenshotOffer != nil }

        FakeModelServer.reset { seen, _ in
            seen.messages.contains { ($0["content"] ?? "").contains("Loaded page.png") } ? .text("The finished page, saying hello.")
                : .toolCall("view_image", #"{"file_path":"page.png"}"#)
        }
        XCTAssertTrue(transport.takeGoalScreenshot(vm))
        XCTAssertNil(vm.screenshotOffer, "taken up")
        try await waitUntil("the pictures") { !vm.running && vm.entries.last?.shots != nil }

        // The agent was told what to show, and that the user asked.
        let asked = try XCTUnwrap(FakeModelServer.seen.first?.lastUser)
        XCTAssertTrue(asked.contains("FINISHED GOAL: say hello on the front page"), asked)
        XCTAssertTrue(vm.entries.contains { $0.message?.text == GoalScreenshot.prompt })
        // The click was the permission: no question, and the chat asks again the next time.
        XCTAssertFalse(notes(vm).contains("denied"))
        XCTAssertFalse(transport.grants(for: vm.id).has(.observe), "screen access was lent for that run only")
        XCTAssertNil(transport.shotRuns[vm.id])

        // The card has the picture as it was captured, on disk.
        let shots = try XCTUnwrap(vm.entries.last?.shots)
        XCTAssertEqual(shots.goal, "say hello on the front page")
        XCTAssertEqual(shots.subject, "page.png")
        XCTAssertEqual(shots.pictures.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(shots.pictures.first?.url)), picture)

        // The model isn't handed the card, and the chat's Markdown names the picture.
        XCTAssertEqual(AppTransport.replayMessages(vm.entries).count, AppTransport.replayMessages(Array(vm.entries.dropLast())).count)
        XCTAssertTrue(transport.transcriptMarkdown(of: vm).contains("Screenshot of page.png:"))

        // After a relaunch it is still there.
        transport.log.flush(wait: true)
        transport = makeTransport()
        let reopened = try XCTUnwrap(transport.sessions.first { $0.id == vm.id })
        transport.hydrate(reopened)
        let kept = try XCTUnwrap(reopened.entries.compactMap(\.shots).first)
        XCTAssertEqual(kept, shots)
        XCTAssertNotNil(kept.pictures.first?.url)
        XCTAssertNil(reopened.screenshotOffer)
    }

    /// A result that moves: the agent shows it with a video, which the card plays, also after a relaunch.
    func testAClipOfTheResultIsShownAndKept() async throws {
        let video = project.appendingPathComponent("demo.mp4")
        try await DrawnClips.make(at: video)
        let vm = transport.newSession(cwd: project.path)
        try await finishGoal("say hello on the front page", writing: "index.html", in: vm)
        try await waitUntil("the offer") { vm.screenshotOffer != nil }

        FakeModelServer.reset { seen, _ in
            seen.messages.contains { ($0["content"] ?? "").contains("Loaded demo.mp4") } ? .text("The hello slides in.")
                : .toolCall("record_video", #"{"file":"demo.mp4"}"#)
        }
        XCTAssertTrue(transport.takeGoalScreenshot(vm))
        try await waitUntil("the clip") { !vm.running && vm.entries.last?.shots != nil }

        let shots = try XCTUnwrap(vm.entries.last?.shots)
        XCTAssertEqual(shots.pictures.map(\.name), ["demo.mp4"], "the clip, not the frames the model was given of it")
        XCTAssertEqual(shots.pictures.map(\.isClip), [true])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(shots.pictures.first?.url)), try Data(contentsOf: video))
        XCTAssertNotEqual(shots.pictures.first?.path, video.path, "the chat has a copy of its own")
        let call = try XCTUnwrap(vm.entries.last { $0.tool?.name == "record_video" }?.tool)
        // The call's own card plays it too: the same clip, from where the chat's takes are kept (see `WorkFiles`), which can be
        // cleared out without the finished work losing its video.
        XCTAssertEqual(call.clips.map(\.name), ["demo.mp4"])
        let take = try XCTUnwrap(call.clips.first?.url)
        XCTAssertEqual(try Data(contentsOf: take), try Data(contentsOf: video))
        XCTAssertNotEqual(take.path, shots.pictures.first?.path)
        XCTAssertTrue(call.images.isEmpty)
        XCTAssertTrue(transport.transcriptMarkdown(of: vm).contains("Video of demo.mp4:"))

        transport.log.flush(wait: true)
        transport = makeTransport()
        let reopened = try XCTUnwrap(transport.sessions.first { $0.id == vm.id })
        transport.hydrate(reopened)
        XCTAssertEqual(reopened.entries.compactMap(\.shots).first, shots)
        XCTAssertNotNil(reopened.entries.last { $0.tool?.name == "record_video" }?.tool?.clips.first?.url)
    }

    func testARunThatTookNoPictureOffersAgain() async throws {
        let vm = transport.newSession(cwd: project.path)
        try await finishGoal("say hello on the front page", writing: "index.html", in: vm)
        try await waitUntil("the offer") { vm.screenshotOffer != nil }
        FakeModelServer.reset { _, _ in .text("There is no browser here to open the page with.") }
        XCTAssertTrue(transport.takeGoalScreenshot(vm))
        try await waitUntil("the offer again") { !vm.running && vm.screenshotOffer != nil }
        XCTAssertTrue(notes(vm).contains("No picture was taken"))
        XCTAssertFalse(vm.entries.contains { $0.shots != nil })
        XCTAssertFalse(transport.grants(for: vm.id).has(.observe))
    }

    func testTryAgainAfterAnErrorTakesTheScreenshot() async throws {
        try png().write(to: project.appendingPathComponent("page.png"))
        let vm = transport.newSession(cwd: project.path)
        try await finishGoal("say hello on the front page", writing: "index.html", in: vm)
        try await waitUntil("the offer") { vm.screenshotOffer != nil }
        FakeModelServer.reset { _, _ in .http(400, #"{"error":"no"}"#) }
        XCTAssertTrue(transport.takeGoalScreenshot(vm))
        try await waitUntil("the error") { !vm.running && vm.screenshotOffer != nil }

        // What Try Again sends is the bubble's text: it takes the screenshot, not just the words to the model.
        FakeModelServer.reset { seen, _ in
            seen.messages.contains { ($0["content"] ?? "").contains("Loaded page.png") } ? .text("The finished page.")
                : .toolCall("view_image", #"{"file_path":"page.png"}"#)
        }
        XCTAssertTrue(transport.send(GoalScreenshot.prompt, sessionID: vm.id))
        try await waitUntil("the pictures") { !vm.running && vm.entries.last?.shots != nil }
        XCTAssertTrue(FakeModelServer.seen.first?.lastUser.contains("FINISHED GOAL:") == true)
    }

    func testPagesAreToldApartByTheirAddress() {
        let vm = transport.newSession(cwd: project.path)
        let run = ShotRun(generation: vm.runGeneration, lent: false)
        transport.shotRuns[vm.id] = run
        func tool(_ id: String, _ name: String, _ preview: String) {
            vm.entries.append(ChatEntry(id: id, kind: .tool(ToolActivity(name: name, preview: preview))))
        }
        func capture(_ id: String, _ bytes: UInt8...) {
            tool(id, bytes.count > 1 ? "browser_batch" : "browser_screenshot", "browser")
            transport.collectShots(vm, toolID: id, images: bytes.map {
                MessageAttachment(kind: .image, name: "\($0).png", data: Data([$0]))
            })
        }
        tool("n1", "browser_navigate", "http://localhost/")
        capture("a", 1)
        capture("b", 2)   // the same page again: the first was still loading
        tool("n2", "browser_navigate", "http://localhost/cart")
        capture("c", 3)
        XCTAssertEqual(GoalScreenshot.keep(run.captures).map(\.name), ["2.png", "3.png"])
        XCTAssertEqual(run.captures.count, 2, "what was replaced isn't held on to")
        tool("n3", "browser_navigate", "reload")
        capture("c2", 7)   // loaded again, it is still the same page
        XCTAssertEqual(GoalScreenshot.keep(run.captures).map(\.name), ["2.png", "7.png"])
        capture("d", 4, 5)
        XCTAssertEqual(GoalScreenshot.keep(run.captures).map(\.name), ["2.png", "7.png", "4.png", "5.png"])
        // Which page going back leads to isn't known: it is another one each time.
        tool("n4", "browser_navigate", "back")
        capture("e", 8)
        tool("n5", "browser_navigate", "back")
        capture("f", 9)
        XCTAssertEqual(GoalScreenshot.keep(run.captures).map(\.name), ["4.png", "5.png", "8.png", "9.png"])
        tool("n6", "browser_navigate", "reload")
        capture("g", 10)
        XCTAssertEqual(GoalScreenshot.keep(run.captures).map(\.name), ["4.png", "5.png", "8.png", "10.png"])
        // Another run's captures aren't its.
        vm.runGeneration &+= 1
        capture("h", 6)
        XCTAssertEqual(run.captures.count, 6)
        transport.shotRuns[vm.id] = nil
    }

    func testStoppingTheRunKeepsTheOfferAndTakesBackScreenAccess() async throws {
        let vm = transport.newSession(cwd: project.path)
        try await finishGoal("say hello on the front page", writing: "index.html", in: vm)
        try await waitUntil("the offer") { vm.screenshotOffer != nil }
        FakeModelServer.reset { _, _ in .slow(10, "too late") }
        XCTAssertTrue(transport.takeGoalScreenshot(vm))
        try await waitUntil("the request") { !FakeModelServer.seen.isEmpty }
        XCTAssertTrue(transport.grants(for: vm.id).has(.observe))
        transport.stopSession(vm.id)
        try await waitUntil("the stop") { !vm.running && vm.screenshotOffer != nil }
        XCTAssertFalse(transport.grants(for: vm.id).has(.observe))
        XCTAssertFalse(notes(vm).contains("No picture was taken"), "the chat already says it was stopped")
    }

    /// Counts calls from any thread.
    private final class Tally: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func add() { lock.withLock { count += 1 } }
    }

    func testTakingAScreenshotLeavesGitAlone() async throws {
        config.gitAutoSync = true
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let calls = Tally()
        transport.gitSync = GitSync(runner: { _, _, _ in
            calls.add()
            return (code: 1, output: "")
        })
        let vm = transport.newSession(cwd: project.path)
        transport.shotRuns[vm.id] = ShotRun(generation: vm.runGeneration, lent: false)
        await transport.syncGitIfNeeded(vm, prompt: "show it")
        XCTAssertEqual(calls.value, 0, "a pull could change the work it is about to show")
        transport.shotRuns[vm.id] = nil
        await transport.syncGitIfNeeded(vm, prompt: "carry on")
        XCTAssertGreaterThan(calls.value, 0)
    }

    // MARK: Storage

    func testTheCardRoundTripsThroughTheLog() throws {
        let shots = WorkShots(goal: "ship it", pictures: [.init(name: "a.png", kind: .image, bytes: 3, path: "/tmp/a.png"),
                                                         .init(name: "b.png", kind: .image, bytes: 4, path: nil)])
        let rows = AppTransport.logRows(for: [ChatEntry(kind: .shots(shots))], sessionID: "s")
        XCTAssertEqual(rows.map(\.kind), ["shots"])
        XCTAssertEqual(AppTransport.replayEntries(rows).first?.shots, shots)
        let named = WorkShots(goal: "ship it", subject: "localhost:3000", pictures: shots.pictures)
        let namedRows = AppTransport.logRows(for: [ChatEntry(kind: .shots(named))], sessionID: "s")
        XCTAssertEqual(AppTransport.replayEntries(namedRows).first?.shots, named)
        XCTAssertEqual(shots.what, "the finished work", "a card from before it said what it is of")
        XCTAssertNil(WorkShots(goal: "g", stored: "not json"))
        XCTAssertNil(WorkShots(goal: "g", stored: "[]"))
        XCTAssertNil(WorkShots(goal: "g", stored: nil))
    }

    // MARK: The popup

    /// The card as the transcript shows it: a row of a lazy stack that scrolls.
    private struct Row: View {
        let shots: WorkShots
        var body: some View {
            ScrollView {
                LazyVStack(alignment: .leading) { WorkShotsCard(shots: shots) }
            }
            .enlargesPictures()
        }
    }

    func testAClickOnThePictureOpensItLarge() async throws {
        let kept = transport.attachments.reference(MessageAttachment(kind: .image, name: "page.png", data: png(1600, 1000)))
        let host = NSHostingView(rootView: Row(shots: WorkShots(goal: "g", pictures: [kept])))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 1_500_000_000)   // the picture is read and decoded off the main thread
        XCTAssertNil(window.attachedSheet)

        // The picture is 480 × 300 under the card's title, at its left edge.
        let point = NSPoint(x: Theme.gutter + 240, y: 420 - 180)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                         timestamp: ProcessInfo.processInfo.systemUptime,
                                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                         clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            window.sendEvent(event)
        }
        try await waitUntil("the popup") { window.attachedSheet != nil }
        try await Task.sleep(nanoseconds: 700_000_000)   // it grows into place
        let opened = try XCTUnwrap(window.attachedSheet?.frame.size)
        let screen = try XCTUnwrap(NSScreen.main?.visibleFrame.size)
        let meant = EnlargedImageSheet.fit(CGSize(width: 1600, height: 1000), on: screen).size
        XCTAssertEqual(opened.width, meant.width, accuracy: 2, "as large as the picture and the screen allow")
        XCTAssertEqual(opened.height, meant.height, accuracy: 2)
        XCTAssertGreaterThan(opened.width, 600, "larger than the 480 points it has in the chat")
    }

    func testThePopupOpensAsLargeAsThePictureAndTheScreenAllow() {
        let screen = CGSize(width: 1440, height: 860)
        let roomy = EnlargedImageSheet.fit(CGSize(width: 1600, height: 1000), on: CGSize(width: 2560, height: 1400))
        XCTAssertEqual(roomy, .init(size: CGSize(width: 1628, height: 1070), scrolls: false), "its own size, with the buttons under it")
        let laptop = EnlargedImageSheet.fit(CGSize(width: 2400, height: 1500), on: screen)
        XCTAssertLessThanOrEqual(laptop.size.width, screen.width * 0.9 + 1)
        XCTAssertLessThanOrEqual(laptop.size.height, screen.height * 0.85 + 1)
        XCTAssertGreaterThan(laptop.size.width, 1000, "still well over the size it has in the chat")
        XCTAssertFalse(laptop.scrolls)
        XCTAssertEqual(EnlargedImageSheet.fit(CGSize(width: 64, height: 48), on: screen).size, EnlargedImageSheet.usual)
        // A full-length page is as wide as there is room for, and scrolls.
        let page = EnlargedImageSheet.fit(CGSize(width: 1440, height: 6000), on: screen)
        XCTAssertTrue(page.scrolls)
        XCTAssertGreaterThan(page.size.width, 1200)
        XCTAssertLessThanOrEqual(page.size.height, screen.height * 0.85 + 1)
        // A phone's and a tablet's screen are looked at whole, however many pixels they have.
        for pixels in [CGSize(width: 1206, height: 2622), CGSize(width: 1080, height: 2520), CGSize(width: 2064, height: 2752)] {
            let device = EnlargedImageSheet.fit(pixels, on: screen)
            XCTAssertFalse(device.scrolls, "\(pixels)")
            XCTAssertLessThanOrEqual(device.size.height, screen.height * 0.85 + 1)
        }
    }

    // MARK: The turn cap

    /// The model calls a tool until it has `steps` results, then says it is done. Every call is a new one: the same
    /// one again and again would end the turn for going in circles.
    private func work(_ steps: Int, then last: String = "All done.") {
        FakeModelServer.reset { seen, _ in
            let step = seen.messages.filter { $0["role"] == "tool" }.count
            return step < steps ? .toolCall("glob", #"{"pattern":"step-\#(step).*"}"#) : .text(last)
        }
    }

    private func toolCalls(_ vm: SessionVM) -> Int { vm.entries.filter { $0.tool != nil }.count }

    func testAChatWorksUntilItIsDone() async throws {
        XCTAssertNil(config.turnStepCap, "no cap unless the user sets one")
        work(130)
        let vm = transport.newSession(cwd: project.path)
        transport.send("look around", sessionID: vm.id)
        try await waitUntil("the turn", timeout: 60) { !vm.running && vm.entries.contains { $0.message?.text == "All done." } }
        XCTAssertEqual(toolCalls(vm), 130, "past the hundred steps a turn used to stop at")
        XCTAssertFalse(notes(vm).contains("Paused after"))
    }

    func testACapPausesTheChatAndContinueCarriesOn() async throws {
        config.turnStepCap = 5
        work(12)
        let vm = transport.newSession(cwd: project.path)
        transport.send("look around", sessionID: vm.id)
        try await waitUntil("the pause") { !vm.running && notes(vm).contains("Paused after 5 steps") }
        XCTAssertEqual(toolCalls(vm), 5)
        // Turned off, the chat's next turn has none.
        config.turnStepCap = nil
        transport.send("continue", sessionID: vm.id)
        try await waitUntil("the rest") { !vm.running && vm.entries.contains { $0.message?.text == "All done." } }
        XCTAssertEqual(toolCalls(vm), 12)
    }

    func testAGoalCarriesOnPastTheCap() async throws {
        config.turnStepCap = 5
        work(12, then: "All done.\nGOAL_COMPLETE")
        let vm = transport.newSession(cwd: project.path)
        transport.send("/goal look around", sessionID: vm.id)
        // In one round: the cap doesn't cut a goal into small pieces either.
        try await waitUntil("the goal") { !vm.running && notes(vm).contains("✅ Goal complete after 1 round —") }
        XCTAssertEqual(toolCalls(vm), 12)
        XCTAssertFalse(notes(vm).contains("Paused after"))
    }

    func testHowManyStepsEachKindOfRunGets() {
        let vm = transport.newSession(cwd: project.path)
        XCTAssertNil(transport.stepCap(for: vm))
        // Taking a picture isn't held to a small cap: starting the app could use it up.
        transport.shotRuns[vm.id] = ShotRun(generation: vm.runGeneration, lent: false)
        XCTAssertNil(transport.stepCap(for: vm))
        config.turnStepCap = 5
        XCTAssertEqual(transport.stepCap(for: vm), AppTransport.goalRoundSteps)
        config.turnStepCap = 250
        XCTAssertEqual(transport.stepCap(for: vm), 250)
        transport.shotRuns[vm.id] = nil
        XCTAssertEqual(transport.stepCap(for: vm), 250)
        // A goal works in rounds of its own, whatever the cap.
        vm.goal = .init(text: "look around", round: 1)
        XCTAssertEqual(transport.stepCap(for: vm), AppTransport.goalRoundSteps)
        config.turnStepCap = 5
        XCTAssertEqual(transport.stepCap(for: vm), AppTransport.goalRoundSteps)
        vm.goal = nil
        XCTAssertEqual(transport.stepCap(for: vm), 5)
    }

    func testAGoalWithoutACapStillWorksInRounds() async throws {
        // Its progress is saved between rounds, so a crash hours in doesn't lose them all.
        work(130, then: "All done.\nGOAL_COMPLETE")
        let vm = transport.newSession(cwd: project.path)
        transport.send("/goal look around", sessionID: vm.id)
        try await waitUntil("the goal", timeout: 60) { !vm.running && notes(vm).contains("✅ Goal complete after 2 rounds") }
        XCTAssertEqual(toolCalls(vm), 130)
        XCTAssertFalse(notes(vm).contains("Paused after"))
    }

    func testAChatThatOnlyRepeatsAFailureStopsAndSaysSo() async throws {
        FakeModelServer.reset { _, _ in .toolCall("read_file", #"{"file_path":"gone.txt"}"#) }
        let vm = transport.newSession(cwd: project.path)
        transport.send("read gone.txt", sessionID: vm.id)
        try await waitUntil("the stop", timeout: 60) { !vm.running && notes(vm).contains("the same calls kept giving the same result") }
        XCTAssertEqual(toolCalls(vm), CircleWatch.limit + 1)
    }

    func testAGoalThatKeepsGoingInCirclesPausesForTheUser() async throws {
        FakeModelServer.reset { _, _ in .toolCall("read_file", #"{"file_path":"gone.txt"}"#) }
        let vm = transport.newSession(cwd: project.path)
        transport.send("/goal read gone.txt", sessionID: vm.id)
        try await waitUntil("the pause", timeout: 60) { !vm.running && notes(vm).contains("⏸ Goal paused") }
        XCTAssertEqual(toolCalls(vm), (CircleWatch.limit + 1) * GoalProtocol.maxStalledRounds)
        XCTAssertNotNil(vm.goalCheckpoint, "it can be resumed")
        XCTAssertTrue(FakeModelServer.seen.contains { $0.lastUser.contains("go at it another way") })
    }

    func testAGoalNoticesACircleThatRunsAcrossTwoRounds() async throws {
        // Eighty useful steps, then only the same failing call. Twenty of those fit into the first round.
        FakeModelServer.reset { seen, _ in
            let step = seen.messages.filter { $0["role"] == "tool" }.count
            return step < 80 ? .toolCall("glob", #"{"pattern":"step-\#(step).*"}"#)
                : .toolCall("read_file", #"{"file_path":"gone.txt"}"#)
        }
        let vm = transport.newSession(cwd: project.path)
        transport.send("/goal read gone.txt", sessionID: vm.id)
        try await waitUntil("the pause", timeout: 60) { !vm.running && notes(vm).contains("⏸ Goal paused") }
        // The second round goes on counting where the first one stopped; the two after it start afresh.
        let circle = CircleWatch.limit + 1
        XCTAssertEqual(toolCalls(vm), 80 + circle * GoalProtocol.maxStalledRounds)
    }

    func testTheSettingsAreKept() {
        config.turnStepCap = 250
        XCTAssertEqual(config.workPictures, .automatic, "unless the user says otherwise")
        config.workPictures = .ask
        let store = UserDefaults(suiteName: defaultsSuite)!
        var again = AppConfig(defaults: store, secrets: MemorySecretStore())
        XCTAssertEqual(again.turnStepCap, 250)
        XCTAssertEqual(again.workPictures, .ask)
        config.turnStepCap = nil
        again = AppConfig(defaults: store, secrets: MemorySecretStore())
        XCTAssertNil(again.turnStepCap, "off is off again after a relaunch")
        // A number out of range in the settings file is brought into it rather than stopping every turn at once.
        store.set(0, forKey: "turn.stepCap.v1")
        XCTAssertEqual(AppConfig(defaults: store, secrets: MemorySecretStore()).turnStepCap, 5)
    }

    func testTheOldSwitchForTheOfferIsCarriedOver() {
        let store = UserDefaults(suiteName: defaultsSuite)!
        func pictures() -> WorkPictures { AppConfig(defaults: store, secrets: MemorySecretStore()).workPictures }
        store.set(false, forKey: "goal.offerScreenshot.v1")
        XCTAssertEqual(pictures(), .off, "off stays off")
        store.set(true, forKey: "goal.offerScreenshot.v1")
        XCTAssertEqual(pictures(), .automatic)
        // What is chosen from now on counts more.
        store.set(false, forKey: "goal.offerScreenshot.v1")
        config.workPictures = .ask
        XCTAssertEqual(pictures(), .ask)
    }
}
