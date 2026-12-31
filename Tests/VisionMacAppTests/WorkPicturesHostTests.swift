import AppKit
import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

private extension SeenRequest {
    /// The run was about to end and is asked to show its work.
    var asksForAPicture: Bool { fresh && lastUser.contains(question) }
    private var question: String { "the user hasn't seen how it looks now" }
    /// Where the last thing it was told is, the pictures its own tools took left out (they go back as a user message).
    private var lastTold: Int? {
        messages.lastIndex { $0["role"] == "user" && $0["content"].map { !$0.contains("image(s) captured by") } == true }
    }
    /// It is still busy with showing its work.
    var isShowing: Bool { lastTold.map { messages[$0]["content"]?.contains(question) == true } ?? false }
    /// How many tools have run since it was told something.
    var results: Int { messages.suffix(from: lastTold ?? 0).filter { $0["role"] == "tool" }.count }
}

private let draw = FakeReply.toolCall("run_shell_command", #"{"command":"cat ../source.png > chart.png"}"#)
private let look = FakeReply.toolCall("view_image", #"{"file_path":"chart.png"}"#)
private let page = FakeReply.toolCall("write_file", #"{"file_path":"index.html","content":"<h1>Hello</h1>"}"#)

/// The pictures a chat shows by itself after a turn or a round of a goal, against the fake model server: free ones, ones
/// it is asked for, and the offer where it may not take one. The work here is a picture file, which every chat may open.
@MainActor
final class WorkPicturesHostTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var config: AppConfig!
    private var transport: AppTransport!
    private var project: URL { dir.appendingPathComponent("site", isDirectory: true) }

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-pictures-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try png().write(to: dir.appendingPathComponent("source.png"))
        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
        FakeModelServer.reset { _, _ in .text("Hello.") }
        defaultsSuite = ThrowawayDefaults.suiteName("vision-pictures-tests")
        config = AppConfig(defaults: UserDefaults(suiteName: defaultsSuite)!, secrets: MemorySecretStore())
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1", model: "stub-model"))
        config.preset = PermissionPreset.fullAccess.rawValue
        config.chatNaming = .off
        config.gitAutoSync = false
        // Deterministic on developer Macs with Ludworks Browser installed too; browser trace parsing is tested as data.
        config.browserToolsEnabled = false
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

    private func png() -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 30, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Send `text` and wait until the chat is idle again. An offer is worked out after that: give it time.
    private func ask(_ text: String, in vm: SessionVM) async throws {
        let before = vm.entries.count
        XCTAssertTrue(transport.send(text, sessionID: vm.id))
        try await waitUntil("“\(text)” to end") { !vm.running && vm.entries.count > before + 1 }
        try await Task.sleep(nanoseconds: 300_000_000)
    }

    /// The offer, which is worked out off the main thread once the chat is idle.
    private func offer(in vm: SessionVM) async throws -> SessionVM.ScreenshotOffer {
        try await waitUntil("the offer") { vm.screenshotOffer != nil }
        return try XCTUnwrap(vm.screenshotOffer)
    }

    private func replies(_ vm: SessionVM) -> [String] {
        vm.entries.compactMap { $0.message }.filter { $0.role == .assistant }.map(\.text)
    }

    private func cards(_ vm: SessionVM) -> [WorkShots] { vm.entries.compactMap(\.shots) }

    /// How often a run was asked to show its work.
    private var timesAsked: Int { FakeModelServer.seen.filter(\.asksForAPicture).count }

    // MARK: After a turn

    func testWhatTheAgentLookedAtLastIsShownForFree() async throws {
        FakeModelServer.reset { seen, _ in
            switch seen.results {
            case 0: return draw
            case 1: return look
            default: return .text("The chart is drawn.")
            }
        }
        let vm = transport.newSession(cwd: project.path)
        try await ask("draw the sales by month", in: vm)
        let card = try XCTUnwrap(cards(vm).first)
        XCTAssertEqual(cards(vm).count, 1)
        XCTAssertEqual(card.subject, "chart.png")
        XCTAssertEqual(card.goal, "draw the sales by month")
        let kept = try XCTUnwrap(card.pictures.first?.path)
        XCTAssertTrue(kept.contains("/attachments/work/\(vm.id)/"), "kept with the chat: \(kept)")
        XCTAssertEqual(vm.entries.last?.shots, card, "under the reply")
        XCTAssertEqual(timesAsked, 0, "it had looked already")
        XCTAssertNil(vm.screenshotOffer, "there is nothing left to offer")

        // The same state again: no second card.
        FakeModelServer.reset { _, _ in .text("You're welcome.") }
        try await ask("thanks", in: vm)
        XCTAssertEqual(cards(vm).count, 1)
        XCTAssertNil(vm.screenshotOffer)

        // And it is there after a relaunch.
        transport.log.flush(wait: true)
        transport = makeTransport()
        let reopened = try XCTUnwrap(transport.sessions.first { $0.id == vm.id })
        transport.hydrate(reopened)
        XCTAssertEqual(cards(reopened), [card])

        // Until the chat goes.
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept))
        transport.deleteSession(vm.id)
        try await waitUntil("its pictures to go") { !FileManager.default.fileExists(atPath: kept) }
    }

    func testARunThatDidNotLookIsAskedOnce() async throws {
        FakeModelServer.reset { seen, _ in
            if seen.isShowing { return seen.results == 0 ? look : .text("A bar for each of the twelve months.") }
            return seen.results == 0 ? draw : .text("The chart is drawn.")
        }
        let vm = transport.newSession(cwd: project.path)
        try await ask("draw the sales by month", in: vm)
        XCTAssertEqual(timesAsked, 1)
        XCTAssertEqual(cards(vm).map(\.subject), ["chart.png"])
        XCTAssertEqual(replies(vm), ["The chart is drawn.", "A bar for each of the twelve months."])
        XCTAssertNil(vm.screenshotOffer)
        XCTAssertNil(transport.watches[vm.id])
    }

    func testAPictureFromBeforeTheLastChangeDoesNotCount() async throws {
        FakeModelServer.reset { seen, _ in
            if seen.isShowing { return seen.results == 0 ? look : .text("The new colours.") }
            switch seen.results {
            case 0: return draw
            case 1: return look
            case 2: return .toolCall("run_shell_command", #"{"command":"sleep 0.1; cat ../source.png > chart.png"}"#)
            default: return .text("The chart is drawn in the new colours.")
            }
        }
        let vm = transport.newSession(cwd: project.path)
        try await ask("draw the sales by month", in: vm)
        XCTAssertEqual(timesAsked, 1)
        XCTAssertEqual(cards(vm).count, 1)
    }

    func testAMockUpItWasGivenIsNotTheWork() async throws {
        try png().write(to: project.appendingPathComponent("mockup.png"))
        FakeModelServer.reset { seen, _ in
            switch seen.results {
            case 0: return page
            case 1: return .toolCall("view_image", #"{"file_path":"mockup.png"}"#)
            default: return .text("It looks like the mock-up.")
            }
        }
        let vm = transport.newSession(cwd: project.path)
        try await ask("build the page in mockup.png", in: vm)
        let offered = try await offer(in: vm)
        XCTAssertEqual(offered.reason, .files(["index.html"]))
        XCTAssertEqual(cards(vm), [])
    }

    func testWorkWithNothingToSeeStaysQuiet() async throws {
        FakeModelServer.reset { seen, _ in
            seen.results == 0 ? .toolCall("write_file", #"{"file_path":"notes.txt","content":"hello"}"#) : .text("Noted.")
        }
        transport.mayRecordScreen = { true }
        let vm = transport.newSession(cwd: project.path)
        try await ask("write that down", in: vm)
        XCTAssertEqual(timesAsked, 0)
        XCTAssertEqual(cards(vm), [])
        XCTAssertNil(vm.screenshotOffer)
    }

    /// What it read up on in the browser is no picture of its work, and which page a picture is of can come from any call that
    /// opens one.
    func testOnlyPagesNearbyGoOnTheCard() async throws {
        let vm = transport.newSession(cwd: project.path)
        let watch = WorkWatch(generation: vm.runGeneration, request: "build the page")
        transport.watches[vm.id] = watch
        let change = try XCTUnwrap(VisualWork.change(request: "build the page", files: ["/p/index.html"], tools: [],
                                                     contents: { _ in nil }))
        watch.asked = true
        watch.judged = (edits: 0, calls: 0, work: WorkDone(change: change, at: watch.start))
        func run(_ id: String, _ tool: String, _ preview: String) {
            vm.entries.append(ChatEntry(id: id, kind: .tool(ToolActivity(name: tool, preview: preview))))
        }
        func capture(_ id: String, _ byte: UInt8) {
            run(id, "browser_screenshot", "browser_screenshot")
            transport.collectShots(vm, toolID: id, images: [MessageAttachment(kind: .image, name: "\(byte).png", data: Data([byte]))])
        }
        run("n1", "browser_navigate", "https://developer.mozilla.org/docs")
        capture("a", 1)
        run("n2", "browser_tabs", "https://example.com")
        capture("b", 2)
        run("n3", "browser_tabs", "select")   // another tab, whatever is on it
        capture("c", 3)
        await transport.showWork(vm, watch)
        XCTAssertEqual(cards(vm), [])
        run("n4", "browser_batch", "http://localhost:5173")
        capture("d", 4)
        run("n5", "browser_tabs", "list")   // the page stays the same
        capture("e", 5)
        await transport.showWork(vm, watch)
        XCTAssertEqual(cards(vm).map(\.subject), ["localhost:5173"])
        XCTAssertEqual(cards(vm).first?.pictures.map(\.name), ["5.png"])
        transport.watches[vm.id] = nil
    }

    /// The page sent the browser on to a sign-in page elsewhere: that isn't the work either.
    func testAPictureOfWhereARedirectLedIsNotTheWork() async throws {
        let vm = transport.newSession(cwd: project.path)
        let watch = WorkWatch(generation: vm.runGeneration, request: "build the page")
        transport.watches[vm.id] = watch
        let change = try XCTUnwrap(VisualWork.change(request: "build the page", files: ["/p/index.html"], tools: [],
                                                     contents: { _ in nil }))
        watch.asked = true
        watch.judged = (edits: 0, calls: 0, work: WorkDone(change: change, at: watch.start))
        vm.entries.append(ChatEntry(id: "n", kind: .tool(ToolActivity(name: "browser_navigate", preview: "http://localhost:5173"))))
        for (id, address) in [("a", "https://accounts.example.com/login"), ("b", "http://localhost:5173/cart")] {
            await transport.showWork(vm, watch)
            XCTAssertEqual(cards(vm), [])
            vm.entries.append(ChatEntry(id: id, kind: .tool(ToolActivity(name: "browser_screenshot", preview: "browser_screenshot"))))
            var picture = MessageAttachment(kind: .image, name: "\(id).png", data: Data([1]))
            picture.page = address
            transport.collectShots(vm, toolID: id, images: [picture])
        }
        await transport.showWork(vm, watch)
        XCTAssertEqual(cards(vm).map(\.subject), ["localhost:5173/cart"])
        XCTAssertEqual(cards(vm).first?.pictures.map(\.name), ["b.png"])
        transport.watches[vm.id] = nil
    }

    /// A checkout or a pull writes files as well. They are somebody else's work.
    func testWhatGitWroteIsNotTheTurnsWork() async throws {
        let script = """
        git init -q && echo '<h1>Hello</h1>' > index.html && git add -A && \
        GIT_COMMITTER_DATE='2024-01-01T00:00:00Z' git -c user.name=Vision -c user.email=tests@example.invalid \
        -c commit.gpgsign=false commit -q -m one
        """
        let made = await ChildProcess.run("/bin/sh", ["-c", "cd '\(project.path)' && \(script)"], timeout: 20)
        XCTAssertEqual(made.status, 0, String(decoding: made.error, as: UTF8.self))
        var trace = WorkTrace(request: "bring it up to date", start: Date(timeIntervalSinceNow: -60), base: project,
                              roots: [project.path])
        trace.tools = ["run_shell_command"]
        trace.toolsSinceEdit = trace.tools
        trace.searchingSince = trace.start
        let pulled = await AppTransport.workDone(trace)
        XCTAssertNil(pulled)
        // What it made itself stands out among them.
        try png().write(to: project.appendingPathComponent("chart.png"))
        let drawn = await AppTransport.workDone(trace)
        XCTAssertEqual(drawn?.change.reason, .files(["chart.png"]))
    }

    /// These cards come after every turn: a capture of a large screen is kept no larger than the popup shows it.
    func testALargePictureIsKeptSmallerOnTheCard() throws {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2_400, pixelsHigh: 1_200, bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                 bytesPerRow: 9_600, bitsPerPixel: 32))
        let pixels = try XCTUnwrap(rep.bitmapData)
        arc4random_buf(pixels, 9_600 * 1_200)
        memset(pixels, 0, 9_600 * 200)   // see-through along the top
        let large = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(large.count, 1_000_000)
        let kept = ImageThumbnails.forCard(MessageAttachment(kind: .image, name: "Game.png", data: large))
        XCTAssertEqual(kept.name, "Game.jpg")
        XCTAssertLessThan(kept.data.count, large.count)
        let shown = try XCTUnwrap(NSBitmapImageRep(data: kept.data))
        XCTAssertEqual(shown.pixelsWide, 2_000)
        XCTAssertEqual(shown.pixelsHigh, 1_000)
        let corner = try XCTUnwrap(shown.colorAt(x: 20, y: 20)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(corner.redComponent, 0.9, "white, not black")

        let small = MessageAttachment(kind: .image, name: "chart.png", data: png())
        XCTAssertEqual(ImageThumbnails.forCard(small).data, small.data)
    }

    // MARK: What it may use

    /// The page can only be shown on the screen here, which this chat hasn't been allowed to see.
    func testWhatNeedsPermissionIsOfferedInstead() async throws {
        config.preset = PermissionPreset.workspaceWrite.rawValue
        transport.mayRecordScreen = { true }
        FakeModelServer.reset { seen, _ in
            if seen.isShowing { return .text("There is no browser on this Mac.") }
            return seen.results == 0 ? page : .text("The page says hello.")
        }
        let vm = transport.newSession(cwd: project.path)
        try await ask("say hello on the front page", in: vm)
        XCTAssertEqual(timesAsked, 0, "it isn't asked for what it may not do")
        let offered = try await offer(in: vm)
        XCTAssertEqual(offered.reason, .files(["index.html"]), "after an ordinary message too")
        XCTAssertEqual(offered.goal, "say hello on the front page")
        XCTAssertFalse(transport.grants(for: vm.id).has(.observe), "nothing was lent")

        // Allowed in this chat, it is.
        transport.grants(for: vm.id).grant(.observe)
        try await ask("bigger, please", in: vm)
        XCTAssertEqual(timesAsked, 1)
        let question = try XCTUnwrap(FakeModelServer.seen.first(where: \.asksForAPicture)?.lastUser)
        XCTAssertTrue(question.contains("`screenshot`"), question)
        XCTAssertTrue(FakeModelServer.seen.last?.messages.first?["content"]?.contains("--- Showing the work ---") == true)
        _ = try await offer(in: vm)   // nothing came of it
    }

    func testTheWaysThatNeedNoQuestion() {
        config.preset = PermissionPreset.workspaceWrite.rawValue
        let vm = transport.newSession(cwd: project.path)
        transport.mayRecordScreen = { true }
        XCTAssertFalse(transport.freeMeans(for: vm).screen)
        XCTAssertTrue(transport.freeMeans(for: vm).files)
        XCTAssertNil(transport.showingMeans(for: vm),
                     "picture files alone aren't worth a rule (mode \(config.workPictures), preset \(vm.preset), route \(String(describing: config.storedRoute(for: vm.id)?.name)))")
        transport.grants(for: vm.id).grant(.observe)
        XCTAssertTrue(transport.freeMeans(for: vm).screen)
        XCTAssertEqual(transport.showingMeans(for: vm)?.screen, true)
        XCTAssertFalse(transport.mayAct(vm))
        // macOS would ask the user itself.
        transport.mayRecordScreen = { false }
        XCTAssertFalse(transport.freeMeans(for: vm).screen)
        transport.grants(for: vm.id).grant(.control)
        XCTAssertTrue(transport.mayAct(vm))
        XCTAssertFalse(transport.mayActUnasked(vm))
        transport.mayPressKeys = { true }
        XCTAssertTrue(transport.mayActUnasked(vm))
        transport.mayRecordScreen = { true }
        config.workPictures = .ask
        XCTAssertNil(transport.showingMeans(for: vm), "mode became \(config.workPictures), preset \(vm.preset)")
        config.workPictures = .automatic
        config.computerToolsEnabled = false
        XCTAssertFalse(transport.freeMeans(for: vm).any,
                       "computer tools \(config.computerToolsEnabled), mode \(config.workPictures), preset \(vm.preset), route \(String(describing: config.storedRoute(for: vm.id)?.name))")
    }

    func testAnAgentThatNeverShowsItIsNotAskedForever() async throws {
        FakeModelServer.reset { seen, _ in
            seen.results == 0 && !seen.isShowing ? draw : .text("The chart is drawn.")
        }
        let vm = transport.newSession(cwd: project.path)
        for turn in 1...3 {
            try await ask("draw it again, take \(turn)", in: vm)
            XCTAssertEqual(timesAsked, min(turn, 2))
            XCTAssertEqual(cards(vm), [])
            let offered = try await offer(in: vm)
            XCTAssertEqual(offered.reason, .files(["chart.png"]))
        }
        // A picture was taken after all: it is asked again.
        FakeModelServer.reset { seen, _ in seen.results == 0 ? look : .text("The chart.") }
        XCTAssertTrue(transport.takeGoalScreenshot(vm))
        try await waitUntil("the picture") { !vm.running && vm.entries.last?.shots != nil }
        XCTAssertNil(transport.missedPictures[vm.id])
    }

    // MARK: The setting

    func testAskOnlyOffersAndOffDoesNothing() async throws {
        FakeModelServer.reset { seen, _ in
            switch seen.results {
            case 0: return draw
            case 1: return look
            default: return .text("The chart is drawn.")
            }
        }
        for (choice, offers) in [(WorkPictures.ask, true), (WorkPictures.off, false)] {
            config.workPictures = choice
            let vm = transport.newSession(cwd: project.path)
            try await ask("draw the sales by month", in: vm)
            XCTAssertEqual(cards(vm), [], choice.label)
            if offers { _ = try await offer(in: vm) } else { XCTAssertNil(vm.screenshotOffer, choice.label) }
        }
        XCTAssertEqual(timesAsked, 0)
    }

    /// Off holds from the moment it is chosen, for the turn that is running too.
    func testSwitchedOffInTheMiddleOfATurnNothingIsShown() async throws {
        FakeModelServer.reset { seen, _ in
            switch seen.results {
            case 0: return draw
            case 1: return look
            default: return .slow(1, "The chart is drawn.")
            }
        }
        let vm = transport.newSession(cwd: project.path)
        XCTAssertTrue(transport.send("draw the sales by month", sessionID: vm.id))
        try await waitUntil("the picture it looked at") { FakeModelServer.seen.contains { $0.results == 2 } }
        config.workPictures = .off
        try await waitUntil("the turn to end") { !vm.running }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(timesAsked, 0)
        XCTAssertEqual(cards(vm), [])
        XCTAssertNil(vm.screenshotOffer)
    }

    // MARK: Background agents

    /// What they report goes to the run at work, and one that only takes a picture would do nothing with it.
    func testNoPictureIsTakenWhileBackgroundAgentsWork() async throws {
        FakeModelServer.reset { seen, _ in
            if seen.messages.first?["content"]?.hasPrefix("You are a focused subagent") == true { return .slow(2, "Three places.") }
            if seen.lastUser.contains("Your background agents finished") { return .text("All of it is on the page.") }
            switch seen.messages.filter({ $0["role"] == "tool" }).count {
            case 0: return page
            case 1: return .toolCall("agent", #"{"description":"look","prompt":"Look around","run_in_background":true}"#)
            default: return .text("I put it together when they are done.")
            }
        }
        let vm = transport.newSession(cwd: project.path)
        XCTAssertTrue(transport.send("say hello on the front page", sessionID: vm.id))
        try await waitUntil("the offer") { !vm.running && vm.screenshotOffer != nil }
        XCTAssertFalse(vm.runningBackgroundJobs.isEmpty)
        XCTAssertFalse(transport.takeGoalScreenshot(vm))
        XCTAssertTrue(vm.entries.contains { $0.message?.text.hasPrefix("Background agents are still working in this chat.") == true })
        try await waitUntil("the chat to carry on") { !vm.running && replies(vm).last == "All of it is on the page." }
        XCTAssertNotNil(vm.screenshotOffer, "it is there again")
        FakeModelServer.reset { _, _ in .text("There is no browser here.") }
        XCTAssertTrue(transport.takeGoalScreenshot(vm))
        try await waitUntil("the picture's run to end") { !vm.running && vm.screenshotOffer != nil }
    }

    /// They did their work before the turn that carries on with it began.
    func testWhatBackgroundAgentsMadeIsShownWhenTheChatCarriesOn() async throws {
        FakeModelServer.reset { seen, _ in
            if seen.messages.first?["content"]?.hasPrefix("You are a focused subagent") == true {
                return seen.fresh ? draw : .text("Drawn.")
            }
            if seen.isShowing { return seen.results == 0 ? look : .text("A bar for each of the twelve months.") }
            if seen.lastUser.contains("Your background agents finished") { return .text("The chart is drawn.") }
            return seen.fresh ? .toolCall("agent", #"{"description":"chart","prompt":"Draw it","run_in_background":true}"#)
                : .text("It is being drawn.")
        }
        let vm = transport.newSession(cwd: project.path)
        XCTAssertTrue(transport.send("draw the sales by month", sessionID: vm.id))
        try await waitUntil("the picture") { !vm.running && !cards(vm).isEmpty }
        XCTAssertEqual(timesAsked, 1)
        XCTAssertEqual(cards(vm).map(\.subject), ["chart.png"])
        XCTAssertEqual(cards(vm).first?.goal, "draw the sales by month")
        XCTAssertNil(vm.screenshotOffer, "it has just been shown")
    }

    /// The user asks for something else while the picture they clicked for is taken: the one from before that is out of date.
    func testAPictureFromBeforeWhatTheUserWroteIsNotShown() async throws {
        config.workPictures = .ask
        FakeModelServer.reset { seen, _ in seen.results == 0 ? draw : .text("The chart is drawn.") }
        let vm = transport.newSession(cwd: project.path)
        try await ask("draw the sales by month", in: vm)
        _ = try await offer(in: vm)
        FakeModelServer.reset { seen, _ in
            if seen.allUserText.contains("put it on a page") { return seen.messages.last?["role"] == "tool" ? .text("It is on a page.") : page }
            return seen.results == 0 ? look : .slow(1.5, "The chart.")
        }
        XCTAssertTrue(transport.takeGoalScreenshot(vm))
        try await waitUntil("the picture to be taken") { FakeModelServer.seen.count == 2 }
        XCTAssertTrue(transport.steer("put it on a page", sessionID: vm.id))
        try await waitUntil("the end") { !vm.running && replies(vm).last == "It is on a page." && vm.screenshotOffer != nil }
        XCTAssertEqual(cards(vm), [])
    }

    // MARK: A goal

    func testEachRoundShowsItsWorkAndTheEndHasNothingLeftToOffer() async throws {
        FakeModelServer.reset { seen, _ in
            if seen.isShowing { return seen.results == 0 ? look : .text("Twelve bars, one for each month.") }
            if seen.results == 0 { return draw }
            return .text(seen.allUserText.contains("[Goal round 2]") ? "Both are drawn.\nGOAL_COMPLETE" : "The first one is drawn.")
        }
        let vm = transport.newSession(cwd: project.path)
        transport.send("/goal draw the sales by month", sessionID: vm.id)
        try await waitUntil("the goal to finish") {
            !vm.running && vm.entries.contains { $0.message?.text.hasPrefix("✅ Goal complete after 2 rounds") == true }
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(cards(vm).count, 2, "one for each round")
        XCTAssertEqual(Set(cards(vm).map(\.goal)), ["draw the sales by month"])
        XCTAssertNil(vm.screenshotOffer, "it has just been shown")
        XCTAssertNil(vm.goalCheckpoint, "the picture's caption didn't take the verdict's place")
    }

    /// Stop while only the picture is missing: the goal was finished before that.
    func testStopWhileItShowsItsWorkLeavesTheGoalFinished() async throws {
        FakeModelServer.reset { seen, _ in
            if seen.isShowing { return .slow(10, "too late") }
            return seen.results == 0 ? draw : .text("The chart is drawn.\nGOAL_COMPLETE")
        }
        let vm = transport.newSession(cwd: project.path)
        transport.send("/goal draw the sales by month", sessionID: vm.id)
        try await waitUntil("the question") { timesAsked == 1 }
        transport.stopSession(vm.id)
        try await waitUntil("the stop") { !vm.running }
        let said = vm.entries.compactMap { $0.message?.text }
        XCTAssertTrue(said.contains { $0.hasPrefix("✅ Goal complete after 1 round") }, "\(said)")
        XCTAssertFalse(said.contains { $0.hasPrefix("Stopped") }, "\(said)")
        XCTAssertNil(vm.goalCheckpoint)
        XCTAssertEqual(cards(vm), [], "a picture that was on its way isn't shown")
    }

    /// The app quits while only the picture is missing: there is nothing to resume. Unless the user has asked for more.
    func testAFinishedGoalThatShowsItsWorkIsNotLeftUnfinished() async throws {
        FakeModelServer.reset { seen, _ in
            if seen.allUserText.contains("make it wider") { return .slow(10, "too late") }
            if seen.isShowing { return .slow(1.5, "Twelve bars.") }
            return seen.results == 0 ? draw : .text("The chart is drawn.\nGOAL_COMPLETE")
        }
        let vm = transport.newSession(cwd: project.path)
        transport.send("/goal draw the sales by month", sessionID: vm.id)
        try await waitUntil("the goal to be saved") { transport.goalCheckpoints.load(vm.id) != nil }
        XCTAssertNotNil(transport.log.session(vm.id)?.turnStartedAt)
        try await waitUntil("the question") { timesAsked == 1 }
        XCTAssertNil(transport.goalCheckpoints.load(vm.id))
        XCTAssertNil(transport.log.session(vm.id)?.turnStartedAt)
        XCTAssertTrue(transport.steer("make it wider", sessionID: vm.id))
        try await waitUntil("the goal to go on") { FakeModelServer.seen.last?.allUserText.contains("make it wider") == true }
        try await waitUntil("it to be saved again") {
            transport.goalCheckpoints.load(vm.id) != nil && transport.log.session(vm.id)?.turnStartedAt != nil
        }
        transport.stopSession(vm.id)
        try await waitUntil("the stop") { !vm.running }
    }

    // MARK: What moves

    func testAGameIsOfferedAsAVideo() async throws {
        config.preset = PermissionPreset.workspaceWrite.rawValue
        FakeModelServer.reset { seen, _ in
            seen.results == 0 ? .toolCall("write_file", #"{"file_path":"player.gd","content":"extends Node2D"}"#) : .text("It jumps.")
        }
        let vm = transport.newSession(cwd: project.path)
        try await ask("make the player jump", in: vm)
        let offered = try await offer(in: vm)
        XCTAssertTrue(offered.moves)
        XCTAssertEqual(offered.button, "Record Video")

        FakeModelServer.reset { _, _ in .text("Godot isn't installed here.") }
        XCTAssertTrue(transport.takeGoalScreenshot(vm))
        try await waitUntil("the offer again") { !vm.running && vm.screenshotOffer != nil }
        XCTAssertTrue(vm.entries.contains { $0.message?.text == GoalScreenshot.videoPrompt })
        let request = try XCTUnwrap(FakeModelServer.seen.first?.lastUser)
        XCTAssertTrue(request.contains("`record_video`"), request)
        XCTAssertTrue(request.contains("Leave out `actions`"), "the click lends no keyboard: \(request)")
        XCTAssertTrue(vm.entries.contains { $0.message?.text.contains("No video was taken. **Record Video** tries again.") == true })
    }
}
