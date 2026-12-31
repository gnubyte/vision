import XCTest
import AppKit
@testable import VisionMacApp
@testable import VisionHarnessCore

/// New chats nobody used go when they are left, every other chat stays, and what was typed in one waits in the prompt
/// box of the next new chat of the same mode and project.
@MainActor
final class NewChatTests: XCTestCase {
    private var dir: URL!
    private var suite: String!
    private var config: AppConfig!
    private var transport: AppTransport!
    /// Every launch of the app in a test, to be stopped at its end.
    private var launches: [AppTransport] = []
    private var composer: Composer!

    private var support: URL { dir.appendingPathComponent("support", isDirectory: true) }

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-new-chats-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
        FakeModelServer.reset { _, _ in .text("Hello!") }
        suite = ThrowawayDefaults.suiteName("vision-new-chats-tests")
        config = AppConfig(defaults: ThrowawayDefaults.open(suite), secrets: MemorySecretStore())
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1", model: "stub-model"))
        config.preset = PermissionPreset.fullAccess.rawValue
        config.computerToolsEnabled = false
        config.chatNaming = .off
        transport = launch()
        composer = Composer(transport)
    }

    override func tearDown() async throws {
        for launch in launches { launch.stopAll() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        OpenAIClient.protocolClassesForTesting = nil
        for launch in launches { launch.log.flush(wait: true) }
        AppTransport.waitForDraftWrites()
        AppTransport.waitForQueueWrites()
        PromptHistoryStore.waitForWrites()
        GoalCheckpointStore.waitForWrites()
        ThrowawayDefaults.remove(suite)
        try? FileManager.default.removeItem(at: dir)
        composer = nil
        launches = []
        transport = nil
        config = nil
    }

    private func launch() -> AppTransport {
        let log = ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true))
        log.writeDelay = 0
        let next = AppTransport(config: config, log: log, queueFile: dir.appendingPathComponent("task-queue.json"),
                                skillLocations: SkillLocations(home: dir, appSupport: support),
                                vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
        next.letsUnusedChatsGo = true
        launches.append(next)
        return next
    }

    /// Quit and open the app again.
    private func relaunch() {
        transport.saveBoxes()
        transport.log.flush(wait: true)
        AppTransport.waitForDraftWrites()
        PromptHistoryStore.waitForWrites()
        transport = launch()
        composer = Composer(transport)
    }

    /// Does with the box what the composer on screen does, in the order it does it.
    @MainActor
    private final class Composer {
        let transport: AppTransport
        var owner: SessionVM?
        var shown = PromptBox()

        init(_ transport: AppTransport) { self.transport = transport }

        /// Another chat came up: what is shown is kept with the one before, then this one's box opens.
        func follow() {
            close()
            guard let vm = transport.selected else { return }
            shown = transport.openBox(for: vm)
            owner = vm
        }

        func type(_ text: String) {
            shown.text = text
            keep()
        }

        func keep() {
            guard let owner else { return XCTFail("no chat on screen") }
            transport.keepBox(shown, for: owner.id)
        }

        func send() {
            guard let owner else { return XCTFail("no chat on screen") }
            XCTAssertTrue(transport.send(shown.text, sessionID: owner.id))
            empty()
        }

        func empty() {
            guard let owner else { return XCTFail("no chat on screen") }
            shown = PromptBox()
            transport.clearBox(for: owner.id)
            // The field is empty now, which is kept like any change.
            keep()
        }

        func close() {
            guard let owner else { return }
            transport.keepBox(shown, for: owner.id)
            transport.closeBox(for: owner.id)
            self.owner = nil
        }
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func reply(in vm: SessionVM) async throws {
        try await waitUntil("a reply") {
            !vm.running && vm.entries.contains { $0.message?.role == .assistant }
        }
    }

    private func project(_ name: String) -> String {
        let url = dir.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private var ids: [String] { transport.sessions.map { $0.id } }
    private func ownFolder(_ vm: SessionVM) -> URL { ChatPrompt.scratchFolder(chatID: vm.id, appSupport: support) }
    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// New Chat, as the app does it, with the composer following.
    @discardableResult
    private func newChat(_ project: String? = nil, _ bucket: SessionVM.HistoryBucket = .chat) -> SessionVM {
        let vm = transport.openNewChat(cwd: project, bucket: bucket)
        composer.follow()
        return vm
    }

    private func newAgent(_ project: String? = nil) -> SessionVM {
        let vm = transport.newAgentSession(cwd: project)
        composer.follow()
        return vm
    }

    private func goTo(_ vm: SessionVM) {
        transport.selectedID = vm.id
        composer.follow()
    }

    /// A chat something was said in, not selected.
    private func usedChat(_ project: String? = nil) -> SessionVM {
        let vm = transport.newSession(cwd: project, select: false)
        transport.recordNote("Here.", in: vm)
        return vm
    }

    /// An unsent text as an earlier version left it: a file named after the chat.
    private func leaveDraft(_ text: String, for key: String, age: TimeInterval) throws {
        let drafts = support.appendingPathComponent("drafts", isDirectory: true)
        try FileManager.default.createDirectory(at: drafts, withIntermediateDirectories: true)
        let file = drafts.appendingPathComponent("\(key).txt")
        try text.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: file.path)
    }

    // MARK: Going

    func testANewChatLeftUnusedGoesWithEverythingOfIts() throws {
        let used = usedChat()
        let new = newChat()
        try FileManager.default.createDirectory(at: ownFolder(new), withIntermediateDirectories: true)
        transport.log.flush(wait: true)
        let file = transport.log.storedURL(new.id)
        XCTAssertTrue(exists(file))

        goTo(used)
        XCTAssertEqual(ids, [used.id])
        XCTAssertEqual(transport.selectedID, used.id, "what the user went to stays selected")
        transport.log.flush(wait: true)
        XCTAssertNil(transport.log.session(new.id))
        XCTAssertFalse(exists(file))
        XCTAssertFalse(exists(ownFolder(new)))
    }

    func testItGoesWhenNothingIsOpenedInstead() {
        newChat()
        transport.selectedID = nil
        XCTAssertEqual(ids, [])
    }

    func testNewChatTwiceIsOneChat() {
        let a = project("a"), b = project("b")
        let first = newChat(a, .code)
        XCTAssertTrue(newChat(a, .code) === first)
        XCTAssertEqual(ids, [first.id])

        // Another project, or another mode, is another chat — and the one left goes.
        let second = newChat(b, .code)
        XCTAssertEqual(ids, [second.id])
        let third = newChat(b, .chat)
        XCTAssertFalse(third === second)
        XCTAssertEqual(third.historyBucket, .chat)
        XCTAssertEqual(ids, [third.id])

        // Used, it is a chat like any other: New Chat makes another.
        transport.recordNote("Here.", in: third)
        let fourth = newChat(b, .chat)
        XCTAssertEqual(Set(ids), [third.id, fourth.id])
    }

    func testAChatMadeInTheBackgroundIsLeftAlone() {
        let quiet = transport.newSession(cwd: nil, select: false)
        let used = usedChat()
        newChat()
        goTo(used)
        XCTAssertEqual(Set(ids), [quiet.id, used.id], "only the chat being left is looked at")
    }

    func testWithoutTheAppAskingForItNothingGoes() {
        transport.letsUnusedChatsGo = false
        let used = usedChat()
        let new = newChat()
        goTo(used)
        XCTAssertNil(transport.removeLeftoverNewChats())
        XCTAssertEqual(Set(ids), [used.id, new.id])
    }

    // MARK: Staying

    func testAnythingDoneInAChatKeepsIt() throws {
        let used = usedChat()
        for use in ChatUse.allCases where use != .automation {
            let vm = newChat()
            XCTAssertNil(transport.use(of: vm), "new before \(use)")
            try give(use, to: vm)
            XCTAssertEqual(transport.use(of: vm), use)
            goTo(used)
            XCTAssertTrue(ids.contains(vm.id), "\(use) keeps it")
            vm.running = false
        }
    }

    private func give(_ use: ChatUse, to vm: SessionVM) throws {
        switch use {
        case .timeline: transport.recordNote("Something happened.", in: vm)
        case .working: vm.running = true
        case .goal: vm.lastGoal = "Ship it"
        case .message: vm.returnedDraft = "Not read"
        case .task: transport.queue.add("Later", workFolder: ownFolder(vm).path)
        case .automation: break     // It always runs too: see testAnAutomationsChatStays.
        case .agents:
            vm.agentRuns = [AgentRun(id: "a", description: "Look", agentType: "explore", isBackground: false, startedAt: .now)]
        case .picture: vm.screenshotOffer = SessionVM.ScreenshotOffer(goal: "Draw it", reason: .described)
        case .worktree: vm.worktreeOptOut = true
        case .person: vm.person = GuardianPerson(id: "p1", displayName: "Pat")
        case .name: transport.renameSession(vm.id, to: "New chat")     // Typed by the user: theirs, whatever it says.
        case .folders: vm.additionalFolders = [dir.path]
        case .settings: vm.thinking = .high
        case .files:
            try FileManager.default.createDirectory(at: ownFolder(vm), withIntermediateDirectories: true)
            try "mine".write(to: ownFolder(vm).appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        }
    }

    /// `/swap` asks the servers before it answers, which takes seconds when one is off: the chat is there for it.
    func testAChatWithAnAnswerOnItsWayStays() async throws {
        let (answers, server) = AsyncStream<String>.makeStream()
        transport.onSwapCommand = { _, vm in
            for await answer in answers {
                if !answer.isEmpty { vm.note(answer) }
                break
            }
        }
        let used = usedChat()
        let vm = newChat()
        composer.type("/swap")
        composer.send()
        goTo(used)
        XCTAssertTrue(ids.contains(vm.id))
        server.yield("The models.")
        try await waitUntil("the answer") { !vm.entries.isEmpty && transport.awaitedAnswers.isEmpty }
        XCTAssertTrue(ids.contains(vm.id))

        // One that came to nothing leaves a new chat nobody used, and the user has already left it.
        let other = newChat()
        composer.type("/swap")
        composer.send()
        goTo(used)
        XCTAssertTrue(ids.contains(other.id))
        server.yield("")
        try await waitUntil("the chat to go") { !ids.contains(other.id) }
        XCTAssertEqual(transport.selectedID, used.id)
    }

    func testAnAutomationsChatStays() async throws {
        // (An automation works until its goal is met.)
        FakeModelServer.reset { _, _ in .slow(0.3, "Done.\nGOAL_COMPLETE") }
        transport.runAutomation(Automation(name: "Nightly", prompt: "Check", schedule: .once(at: .now)))
        let run = try XCTUnwrap(transport.sessions.first)
        let used = usedChat()
        goTo(run)
        goTo(used)
        XCTAssertTrue(ids.contains(run.id), "while it runs")
        try await waitUntil("the run to end") { !run.running }
        goTo(run)
        goTo(used)
        XCTAssertTrue(ids.contains(run.id), "and after")
    }

    /// Timelines are read when a chat is opened: one that shows nothing yet may hold a year of work.
    func testAChatWhoseHistoryIsOnlyOnDiskStays() async throws {
        let old = newChat()
        composer.type("hello")
        composer.send()
        try await reply(in: old)
        // Nothing but its timeline tells it from a new one.
        transport.renameSession(old.id, to: "New chat", source: .auto)
        let front = newChat()
        transport.recordNote("Here.", in: front)
        relaunch()

        let stored = try XCTUnwrap(transport.sessions.first { $0.id == old.id })
        XCTAssertTrue(stored.entries.isEmpty, "not read yet")
        XCTAssertEqual(transport.use(of: stored), .timeline)
        await transport.removeLeftoverNewChats()?.value
        XCTAssertTrue(ids.contains(old.id))
        // Opened and left before its timeline arrived.
        transport.selectedID = old.id
        transport.selectedID = front.id
        XCTAssertTrue(ids.contains(old.id))
    }

    /// The user left a new chat for a screen without one: the queue's next task isn't what comes up on the way back.
    func testTheQueueOpensNothingWhereNothingIsOpenOnPurpose() async throws {
        FakeModelServer.reset { _, _ in .slow(0.3, "GOAL_COMPLETE") }
        transport.adoptProject(URL(fileURLWithPath: project("main")))
        _ = transport.queueAdd("First")
        _ = transport.queueAdd("Second")
        transport.startQueue()
        try await waitUntil("the first task") { !FakeModelServer.seen.isEmpty }
        let new = newChat()
        transport.leaveNothingOpen()
        XCTAssertFalse(ids.contains(new.id))
        try await waitUntil("the queue") { !transport.queueRunning }
        XCTAssertEqual(transport.queue.tasks.compactMap { $0.sessionID }.count, 2, "both ran")
        XCTAssertNil(transport.selectedID)

        newChat()
        XCTAssertFalse(transport.nothingOpenOnPurpose, "until a chat is opened again")
    }

    func testAFileThatCantBeReadCountsAsHistory() throws {
        let file = dir.appendingPathComponent("chat.json")
        XCTAssertEqual(ConversationLog.storedRows(at: file), .empty, "never written")
        try "not a chat".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(ConversationLog.storedRows(at: file), .unknown)
        try Data(repeating: 0x20, count: 100_000).write(to: file)
        XCTAssertEqual(ConversationLog.storedRows(at: file), .present, "too big to be empty: not read to find out")

        let other = dir.appendingPathComponent("other.json")
        try FileManager.default.createDirectory(at: ChatBlobs.directory(forChatFile: other), withIntermediateDirectories: true)
        XCTAssertEqual(ConversationLog.storedRows(at: other), .present, "output kept beside it")
        XCTAssertEqual(transport.log.storedRows("nobody"), .unknown)
    }

    func testATitleIsAPlaceholderOnlyWhenNobodyChoseIt() {
        XCTAssertTrue(AppTransport.isPlaceholder(title: "New chat", source: .auto, isAgent: false))
        XCTAssertTrue(AppTransport.isPlaceholder(title: "New chat", source: nil, isAgent: false), "from before it was kept")
        XCTAssertTrue(AppTransport.isPlaceholder(title: "Agent", source: .auto, isAgent: true))
        XCTAssertFalse(AppTransport.isPlaceholder(title: "Agent", source: .auto, isAgent: false))
        XCTAssertFalse(AppTransport.isPlaceholder(title: "New chat", source: .user, isAgent: false))
        XCTAssertFalse(AppTransport.isPlaceholder(title: "Fix the login", source: .auto, isAgent: false))
        XCTAssertFalse(AppTransport.isPlaceholder(title: "🚀 Ship", source: nil, isAgent: false))
    }

    // MARK: At launch

    func testTheLaunchClearsAwayThePileButNotTheOneOnScreen() async throws {
        let a = project("a")
        var pile: [String] = []
        for _ in 0..<6 { pile.append(transport.newSession(cwd: a, select: false).id) }
        let withFile = transport.newSession(cwd: nil, select: false)
        try give(.files, to: withFile)
        let withGoal = transport.newSession(cwd: a, select: false)
        transport.goalCheckpoints.save(GoalCheckpoint(chatID: withGoal.id, goal: "Ship it"))
        GoalCheckpointStore.waitForWrites()
        let used = usedChat(a)
        let front = newChat(a, .code)
        relaunch()

        XCTAssertEqual(ids.count, pile.count + 4)
        transport.selectedID = front.id
        composer.follow()
        await transport.removeLeftoverNewChats()?.value
        XCTAssertEqual(Set(ids), [withFile.id, withGoal.id, used.id, front.id])
        XCTAssertEqual(transport.selectedID, front.id)
    }

    func testAChatUsedWhileTheLaunchLooksStays() async {
        let quiet = transport.newSession(cwd: nil, select: false)
        let look = transport.removeLeftoverNewChats()
        XCTAssertNotNil(look)
        transport.recordNote("Just now.", in: quiet)
        await look?.value
        XCTAssertEqual(ids, [quiet.id])
    }

    // MARK: What was typed

    func testHalfAnIdeaWaitsInTheNextNewChatOfThatProjectAndMode() {
        let a = project("a"), b = project("b")
        let used = usedChat(a)
        newChat(a, .code)
        composer.type("half an idea")
        goTo(used)
        XCTAssertEqual(ids, [used.id], "the chat goes")
        XCTAssertEqual(composer.shown.text, "", "and its text isn't put in another chat")

        newChat(b, .code)
        XCTAssertEqual(composer.shown.text, "", "nor in another project")
        composer.type("for b")
        newChat(a, .chat)
        XCTAssertEqual(composer.shown.text, "", "nor in another mode")
        newChat(nil, .chat)
        XCTAssertEqual(composer.shown.text, "", "nor without a project")

        newChat(a, .code)
        XCTAssertEqual(composer.shown.text, "half an idea")
        newChat(b, .code)
        XCTAssertEqual(composer.shown.text, "for b")
    }

    func testAgentChatAndCodeDraftsDoNotLeakIntoOneAnother() {
        let a = project("a")
        newChat(a, .code)
        composer.type("code draft")

        let agent = newAgent()
        XCTAssertNil(agent.cwd)
        XCTAssertTrue(agent.isAgent)
        XCTAssertEqual(composer.shown.text, "", "no Code draft in Agent")
        composer.type("agent draft")

        newChat(nil, .chat)
        XCTAssertEqual(composer.shown.text, "", "no Agent draft in Chat")
        composer.type("chat draft")

        newChat(a, .code)
        XCTAssertEqual(composer.shown.text, "code draft")
        newAgent()
        XCTAssertEqual(composer.shown.text, "agent draft")
        newChat(nil, .chat)
        XCTAssertEqual(composer.shown.text, "chat draft")
    }

    func testFolderedAndFolderlessAgentDraftsStayApartFromEachOtherAndOrdinaryChats() {
        let a = project("a")
        newAgent()
        composer.type("folderless agent")
        newAgent(a)
        XCTAssertEqual(composer.shown.text, "")
        composer.type("agent in a")

        newAgent()
        XCTAssertEqual(composer.shown.text, "folderless agent")
        newChat(a, .chat)
        XCTAssertEqual(composer.shown.text, "", "Agent text never becomes Chat text for the same folder")
        newChat(a, .code)
        XCTAssertEqual(composer.shown.text, "", "nor Code text")
        newAgent(a)
        XCTAssertEqual(composer.shown.text, "agent in a")
    }

    func testItSurvivesARelaunch() throws {
        let a = project("a")
        let used = usedChat(a)
        newChat(a, .code)
        composer.type("half an idea\n")
        relaunch()
        // On the new chat it was typed in, or on another one there: the same text.
        composer.follow()
        XCTAssertEqual(composer.shown.text, "half an idea\n")
        goTo(try XCTUnwrap(transport.sessions.first { $0.id == used.id }))
        relaunch()
        newChat(a, .code)
        XCTAssertEqual(composer.shown.text, "half an idea\n")
    }

    func testSendingEmptiesIt() async throws {
        let first = newChat()
        composer.type("hello")
        composer.send()
        // Typed before anything noticed the chat is a used one now: it is this chat's.
        composer.type("and then")
        let second = newChat()
        XCTAssertFalse(second === first)
        XCTAssertEqual(composer.shown.text, "", "neither what was sent nor what came after")
        goTo(first)
        XCTAssertEqual(composer.shown.text, "and then")
        try await reply(in: first)
        relaunch()
        newChat()
        XCTAssertEqual(composer.shown.text, "")
    }

    /// Code mode's two layouts each draw the chat: one view comes up before the other has gone.
    func testSendingEmptiesItInASecondViewOfTheChatToo() async throws {
        let vm = newChat()
        composer.type("hello")
        let second = Composer(transport)
        second.follow()
        XCTAssertEqual(second.shown.text, "hello")
        composer.close()
        composer = second
        composer.send()
        try await reply(in: vm)
        newChat()
        XCTAssertEqual(composer.shown.text, "")
    }

    func testAChatWithSomethingInItKeepsItsOwnText() {
        let used = usedChat()
        goTo(used)
        composer.type("for this chat")
        newChat()
        XCTAssertEqual(composer.shown.text, "")
        goTo(used)
        XCTAssertEqual(composer.shown.text, "for this chat")
        transport.deleteSession(used.id)
        composer.follow()
        XCTAssertEqual(transport.savedDraft(used.id), "", "gone with the chat")
    }

    func testAChatUsedAfterTypingTakesTheTextWithIt() {
        let vm = newChat()
        composer.type("half an idea")
        transport.renameSession(vm.id, to: "Plans")
        newChat()
        XCTAssertEqual(composer.shown.text, "")
        goTo(vm)
        XCTAssertEqual(composer.shown.text, "half an idea")
    }

    func testClearingWipesWhatWasSaved() {
        newChat()
        composer.type("never mind")
        transport.saveBoxes()
        composer.empty()
        relaunch()
        newChat()
        XCTAssertTrue(composer.shown.isEmpty)
    }

    func testVoiceInputStartsWithAnEmptyBoxAndLosesNothing() {
        let first = newChat()
        composer.type("typed before")
        let spoken = transport.openNewChat(cwd: nil, bucket: .chat, emptyBox: true)
        composer.follow()
        XCTAssertFalse(spoken === first)
        XCTAssertEqual(composer.shown.text, "")
        composer.type("said")
        composer.send()
        newChat()
        XCTAssertEqual(composer.shown.text, "typed before")
    }

    func testPicturesAndFoldersFollowTheText() async throws {
        let key = NewChatBox.key(isAgent: false, inCode: false, project: nil)
        let picture = MessageAttachment(kind: .image, name: "shot.png", data: Data([1, 2, 3]))
        newChat()
        composer.shown = PromptBox(text: "like this", attachments: [picture],
                                   folders: [dir.path], fileLinks: ["/tmp/spec.md"])
        composer.keep()
        try await waitUntil("the picture to be kept") { transport.heldBoxes[key]?.kept.isEmpty == false }

        goTo(usedChat())
        XCTAssertTrue(composer.shown.isEmpty)
        newChat()
        XCTAssertEqual(composer.shown.text, "like this", "still cards, so no lines for them in the text")
        XCTAssertEqual(composer.shown.attachments.map { $0.name }, ["shot.png"])
        XCTAssertEqual(composer.shown.folders, [dir.path])
        XCTAssertEqual(composer.shown.fileLinks, ["/tmp/spec.md"])

        // The cards are gone with the app; their lines are in the text.
        relaunch()
        newChat()
        let links = ComposerLinks.links(in: composer.shown.text)
        XCTAssertTrue(composer.shown.text.hasPrefix("like this\n"))
        XCTAssertTrue(links.contains(.folder(dir.path)))
        XCTAssertTrue(links.contains(.file("/tmp/spec.md")))
        XCTAssertEqual(links.filter { $0.kind == .image }.count, 1)
    }

    /// A large picture takes a moment to read. It goes where it was dropped, whatever is on screen by then.
    func testAPictureReadTooLateGoesIntoItsOwnBox() throws {
        let a = project("a"), b = project("b")
        let picture = MessageAttachment(kind: .image, name: "shot.png", data: Data([1, 2, 3]))
        let dropped = newChat(a)
        composer.type("like this")
        let place = try XCTUnwrap(transport.place(of: dropped.id))
        XCTAssertTrue(transport.shows(place, in: dropped.id))

        let other = newChat(b)
        XCTAssertFalse(transport.shows(place, in: other.id))
        XCTAssertFalse(transport.shows(place, in: nil))
        transport.add(PromptBox(attachments: [picture]), to: place)
        XCTAssertTrue(transport.contents(ofBox: NewChatBox.key(for: other)).isEmpty)
        let next = newChat(a)
        XCTAssertTrue(transport.shows(place, in: next.id), "the chat it was dropped in has gone; this one has its box")
        XCTAssertEqual(composer.shown.text, "like this")
        XCTAssertEqual(composer.shown.attachments, [picture])

        // A chat that stays has its own, until it is deleted.
        let used = usedChat(a)
        goTo(used)
        let its = try XCTUnwrap(transport.place(of: used.id))
        XCTAssertNil(its.newChats)
        let last = newChat(b)
        transport.add(PromptBox(fileLinks: ["/tmp/spec.md"]), to: its)
        goTo(used)
        XCTAssertEqual(composer.shown.fileLinks, ["/tmp/spec.md"])
        transport.deleteSession(used.id)
        transport.add(PromptBox(fileLinks: ["/tmp/late.md"]), to: its)
        XCTAssertNil(transport.heldBoxes[used.id])
        XCTAssertFalse(transport.shows(its, in: last.id))
    }

    /// The worktree is removed when its chat is finished: what was typed in a new chat there waits in the repository.
    func testAWorktreesNewChatsShareTheRepositorysBox() throws {
        let repo = project("app"), worktree = project("app-worktrees/fix-login")
        let first = newChat(worktree)
        composer.type("half an idea")
        let second = newChat(repo)
        XCTAssertFalse(second === first)
        XCTAssertEqual(second.cwd, repo, "a chat in the worktree isn't the new chat of the repository")
        XCTAssertEqual(ids, [second.id])
        XCTAssertEqual(composer.shown.text, "half an idea")

        func key(_ project: String) -> String { NewChatBox.key(isAgent: false, inCode: false, project: project) }
        XCTAssertEqual(key(worktree), key(repo))
        try FileManager.default.removeItem(atPath: worktree)
        XCTAssertEqual(key(worktree), key(repo), "also at the launch after it went")
        XCTAssertNotEqual(key(project("lone-worktrees/x")), key(dir.appendingPathComponent("lone").path),
                          "no repository there: a folder like any other")
    }

    // MARK: Messages handed back

    /// Nothing else holds the message by then, and the chat says it is back in the box.
    func testAMessageHandedBackToAChatThatIsntOpenIsOnDisk() throws {
        let used = usedChat()
        goTo(used)
        composer.type("typed since")
        newChat()
        transport.returnToBox("never read", attachments: [], in: used)
        XCTAssertNil(used.returnedDraft)

        // The app crashes: nothing is saved on the way out.
        transport.log.flush(wait: true)
        AppTransport.waitForDraftWrites()
        transport = launch()
        composer = Composer(transport)
        let again = try XCTUnwrap(transport.sessions.first { $0.id == used.id })
        goTo(again)
        XCTAssertEqual(composer.shown.text, "never read\n\ntyped since")
    }

    /// The composer of the open chat takes it; until then it is as safe as what was typed.
    func testAMessageHandedBackToTheOpenChatIsntLost() {
        let used = usedChat()
        goTo(used)
        composer.type("typed since")
        transport.returnToBox("never read", attachments: [], in: used)
        transport.returnToBox("nor this", attachments: [], in: used)
        XCTAssertEqual(used.returnedDraft, "never read\n\nnor this")
        relaunch()
        XCTAssertEqual(transport.savedDraft(used.id), "never read\n\nnor this\n\ntyped since")
    }

    func testArchivingKeepsAMessageHandedBack() {
        let used = usedChat()
        goTo(used)
        transport.returnToBox("never read", attachments: [], in: used)
        transport.archiveSession(used.id, reason: "test")
        composer.follow()
        XCTAssertFalse(ids.contains(used.id))
        XCTAssertEqual(transport.savedDraft(used.id), "never read")
    }

    // MARK: Text from before this version

    func testOldDraftsOfEmptyChatsAreKeptNewestFirst() async throws {
        let a = project("a")
        let one = transport.newSession(cwd: a, select: false)
        let two = transport.newSession(cwd: a, select: false)
        let three = transport.newSession(cwd: a, select: false)
        goTo(usedChat(a))
        try leaveDraft("the first idea", for: one.id, age: 7200)
        try leaveDraft("the second idea", for: two.id, age: 3600)
        try leaveDraft("the first idea", for: three.id, age: 9000)
        try leaveDraft("the latest", for: NewChatBox.key(isAgent: false, inCode: true, project: a), age: 60)

        await transport.removeLeftoverNewChats()?.value
        newChat(a, .code)
        XCTAssertEqual(composer.shown.text, "the latest\n\nthe second idea\n\nthe first idea")
        XCTAssertEqual(transport.savedDraft(one.id), "", "moved, not copied")
    }

    /// What is on screen is written over the box with every key: the clean-up must not put anything there meanwhile.
    func testOldDraftsDontGetLostBehindAnOpenBox() async throws {
        let old = transport.newSession(cwd: nil, select: false)
        try leaveDraft("from before", for: old.id, age: 3600)
        let front = newChat()
        composer.type("typing")
        await transport.removeLeftoverNewChats()?.value
        XCTAssertEqual(ids, [front.id])
        composer.type("typing on")
        goTo(usedChat())
        newChat()
        XCTAssertEqual(composer.shown.text, "typing on\n\nfrom before")
    }

    /// The same when the clean-up is through before the box on screen has opened.
    func testOldDraftsWaitBesideABoxThatHasntOpenedYet() async throws {
        let front = newChat()
        composer.type("typing")
        relaunch()
        let old = transport.newSession(cwd: nil, select: false)
        try leaveDraft("from before", for: old.id, age: 3600)
        transport.selectedID = front.id
        await transport.removeLeftoverNewChats()?.value
        XCTAssertEqual(ids, [front.id])
        composer.follow()
        XCTAssertEqual(composer.shown.text, "typing")
        goTo(usedChat())
        newChat()
        XCTAssertEqual(composer.shown.text, "typing\n\nfrom before")
    }

    func testAnEmptyChatsOwnDraftIsThereWhenItIsOpened() throws {
        let old = transport.newSession(cwd: nil, select: false)
        try leaveDraft("from before", for: old.id, age: 3600)
        goTo(old)
        XCTAssertEqual(composer.shown.text, "from before")
        composer.empty()
        goTo(usedChat())
        newChat()
        XCTAssertEqual(composer.shown.text, "")
    }

    // MARK: The parts

    func testTheBoxOfNewChatsIsPerModeAndProject() {
        let a = NewChatBox.key(isAgent: false, inCode: true, project: "/Users/pat/a/app")
        XCTAssertEqual(a, NewChatBox.key(isAgent: false, inCode: true, project: "/Users/pat/a/app/"))
        XCTAssertNotEqual(a, NewChatBox.key(isAgent: false, inCode: false, project: "/Users/pat/a/app"))
        XCTAssertNotEqual(a, NewChatBox.key(isAgent: false, inCode: true, project: "/Users/pat/b/app"), "same name, other place")
        XCTAssertNotEqual(a, NewChatBox.key(isAgent: false, inCode: true, project: nil))
        XCTAssertEqual(NewChatBox.key(isAgent: false, inCode: false, project: nil),
                       NewChatBox.key(isAgent: false, inCode: false, project: ""))
        let folderlessAgent = NewChatBox.key(isAgent: true, inCode: false, project: nil)
        let agentA = NewChatBox.key(isAgent: true, inCode: false, project: "/Users/pat/a/app")
        XCTAssertEqual(folderlessAgent, "new.agent", "existing folderless Agent drafts keep their key")
        XCTAssertEqual(folderlessAgent, NewChatBox.key(isAgent: true, inCode: true, project: nil))
        XCTAssertEqual(agentA, NewChatBox.key(isAgent: true, inCode: true, project: "/Users/pat/a/app/"))
        XCTAssertNotEqual(agentA, folderlessAgent)
        XCTAssertNotEqual(agentA, a, "Agent and Code never share a draft box")
        XCTAssertNotEqual(agentA, NewChatBox.key(isAgent: false, inCode: false, project: "/Users/pat/a/app"))
        XCTAssertFalse(a.contains("/"), "it names a file")
    }

    func testJoiningBoxesKeepsEveryWordAndCardOnce() {
        XCTAssertTrue(PromptBox.joined([]).isEmpty)
        XCTAssertEqual(PromptBox.joined([PromptBox(text: "as typed \n"), PromptBox()]).text, "as typed \n")
        let picture = MessageAttachment(kind: .image, name: "a.png", data: Data([1]))
        let both = PromptBox.joined([
            PromptBox(text: "new", attachments: [picture], folders: ["/a"]),
            PromptBox(text: "old\n"),
            PromptBox(text: " new", attachments: [picture], folders: ["/a", "/b"], fileLinks: ["/c.txt"]),
        ])
        XCTAssertEqual(both.text, "new\n\nold")
        XCTAssertEqual(both.attachments, [picture])
        XCTAssertEqual(both.folders, ["/a", "/b"])
        XCTAssertEqual(both.fileLinks, ["/c.txt"])
    }

    @MainActor
    private final class UndoKeeper: NSObject, NSTextViewDelegate {
        let undo = UndoManager()
        func undoManager(for view: NSTextView) -> UndoManager? { undo }
    }

    func testClearingThePromptCanBeUndone() {
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        let keeper = UndoKeeper()
        field.delegate = keeper
        field.allowsUndo = true
        field.string = "half an idea"
        let editor = ComposerEditor()
        XCTAssertFalse(editor.replace("half an idea", with: ""), "no field yet")
        editor.textView = field
        XCTAssertFalse(editor.replace("another chat's", with: ""), "the field hasn't caught up with the chat on screen")
        XCTAssertTrue(editor.replace("half an idea", with: ""))
        XCTAssertEqual(field.string, "")
        XCTAssertTrue(keeper.undo.canUndo)
        keeper.undo.undo()
        XCTAssertEqual(field.string, "half an idea")

        // Another chat's box is about to show: there is nothing of this one to put back into it.
        XCTAssertTrue(editor.replace("half an idea", with: "half"))
        editor.forgetUndo()
        if keeper.undo.canUndo { keeper.undo.undo() }
        XCTAssertEqual(field.string, "half")
        XCTAssertTrue(editor.replace("half", with: "half an idea"))

        field.isEditable = false
        XCTAssertFalse(editor.replace("half an idea", with: ""), "not while the field takes no typing")
    }
}
