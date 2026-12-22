import XCTest
import AppKit
@testable import VisionMacApp
@testable import VisionHarnessCore

/// The picture of a finished goal, end to end against the fake model server: when it is offered, the turn that takes
/// it, the pictures kept in the chat, and the popup's size. And the turn cap: none unless the user sets one.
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
        config.offersGoalScreenshots = false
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

    // MARK: Taking it

    func testTheScreenshotIsTakenShownAndKept() async throws {
        let picture = png()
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
        XCTAssertEqual(shots.pictures.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(shots.pictures.first?.url)), picture)

        // The model isn't handed the card, and the chat's Markdown names the picture.
        XCTAssertEqual(AppTransport.replayMessages(vm.entries).count, AppTransport.replayMessages(Array(vm.entries.dropLast())).count)
        XCTAssertTrue(transport.transcriptMarkdown(of: vm).contains("Screenshot of the finished work"))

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

    // MARK: Storage

    func testTheCardRoundTripsThroughTheLog() throws {
        let shots = WorkShots(goal: "ship it", pictures: [.init(name: "a.png", kind: .image, bytes: 3, path: "/tmp/a.png"),
                                                         .init(name: "b.png", kind: .image, bytes: 4, path: nil)])
        let rows = AppTransport.logRows(for: [ChatEntry(kind: .shots(shots))], sessionID: "s")
        XCTAssertEqual(rows.map(\.kind), ["shots"])
        XCTAssertEqual(AppTransport.replayEntries(rows).first?.shots, shots)
        XCTAssertNil(WorkShots(goal: "g", stored: "not json"))
        XCTAssertNil(WorkShots(goal: "g", stored: "[]"))
        XCTAssertNil(WorkShots(goal: "g", stored: nil))
    }

    // MARK: The popup

    func testThePopupOpensAsLargeAsThePictureAndTheScreenAllow() {
        let roomy = EnlargedImageSheet.size(for: CGSize(width: 1600, height: 1000), on: CGSize(width: 2560, height: 1400))
        XCTAssertEqual(roomy, CGSize(width: 1628, height: 1070), "its own size, with the buttons under it")
        let laptop = EnlargedImageSheet.size(for: CGSize(width: 1600, height: 1000), on: CGSize(width: 1440, height: 860))
        XCTAssertLessThanOrEqual(laptop.width, 1440 * 0.9)
        XCTAssertLessThanOrEqual(laptop.height, 860 * 0.85)
        XCTAssertGreaterThan(laptop.width, 1000, "still well over the size it has in the chat")
        XCTAssertEqual(EnlargedImageSheet.size(for: CGSize(width: 64, height: 48), on: CGSize(width: 1440, height: 860)),
                       EnlargedImageSheet.smallest)
    }

    // MARK: The turn cap

    /// The model calls a tool until it has `steps` results, then says it is done.
    private func work(_ steps: Int, then last: String = "All done.") {
        FakeModelServer.reset { seen, _ in
            seen.messages.filter { $0["role"] == "tool" }.count < steps ? .toolCall("list_directory", #"{"path":"."}"#) : .text(last)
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
        try await waitUntil("the goal") { !vm.running && notes(vm).contains("✅ Goal complete after 3 rounds") }
        XCTAssertEqual(toolCalls(vm), 12)
        XCTAssertFalse(notes(vm).contains("Paused after"))
    }

    func testTheSettingsAreKept() {
        config.turnStepCap = 250
        config.offersGoalScreenshots = false
        let store = UserDefaults(suiteName: defaultsSuite)!
        var again = AppConfig(defaults: store, secrets: MemorySecretStore())
        XCTAssertEqual(again.turnStepCap, 250)
        XCTAssertFalse(again.offersGoalScreenshots)
        config.turnStepCap = nil
        again = AppConfig(defaults: store, secrets: MemorySecretStore())
        XCTAssertNil(again.turnStepCap, "off is off again after a relaunch")
        // A number out of range in the settings file is brought into it rather than stopping every turn at once.
        store.set(0, forKey: "turn.stepCap.v1")
        XCTAssertEqual(AppConfig(defaults: store, secrets: MemorySecretStore()).turnStepCap, 5)
    }
}
