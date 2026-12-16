import XCTest
import Observation
@testable import VisionMacApp
@testable import VisionHarnessCore

/// A secret store that counts how often it is touched.
private final class CountingSecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private let inner = MemorySecretStore()
    private var _writes = 0
    private var _lookups = 0
    var writes: Int { lock.withLock { _writes } }
    var lookups: Int { lock.withLock { _lookups } }

    func read(service: String, account: String) -> String? {
        inner.read(service: service, account: account)
    }

    func write(_ value: String?, service: String, account: String) {
        lock.withLock { _writes += 1 }
        inner.write(value, service: service, account: account)
    }

    func lookup(service: String, account: String) -> SecretLookup {
        lock.withLock { _lookups += 1 }
        return inner.lookup(service: service, account: account)
    }
}

/// The caches, throttles and memoized work behind the settings pages and secondary sheets: each must give the same
/// answers as the work it replaced, and skip the work it is there to skip.
@MainActor
final class SettingsResponsivenessTests: XCTestCase {
    private var suites: [String] = []
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-resp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for suite in suites { ThrowawayDefaults.remove(suite) }
        suites = []
        PromptHistoryStore.waitForWrites()  // a prompt-history write still queued would put the folder back
        try? FileManager.default.removeItem(at: dir)
    }

    private func defaults() -> UserDefaults {
        let suite = ThrowawayDefaults.suiteName("vision.resp.test")
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    // MARK: AppConfig writes one key per change

    func testASettingChangeWritesOnlyItsOwnKeyAndNeverTouchesTheKeychain() {
        let store = defaults(), secrets = CountingSecretStore()
        let config = AppConfig(defaults: store, secrets: secrets)
        config.shield.customTerms = ["Acme"]
        let writes = secrets.writes, lookups = secrets.lookups
        store.removeObject(forKey: "providers.v2")

        for width in stride(from: 300.0, through: 420.0, by: 1) { config.planPanelWidth = width }
        config.editorFontSize = 15
        config.maxImagesPerRequest = 7

        XCTAssertEqual(secrets.writes, writes, "a plan-panel drag or a slider tick doesn't write the Keychain")
        XCTAssertEqual(secrets.lookups, lookups)
        XCTAssertNil(store.data(forKey: "providers.v2"), "nor re-encode every route")

        let again = AppConfig(defaults: store, secrets: secrets)
        XCTAssertEqual(again.planPanelWidth, 420)
        XCTAssertEqual(again.editorFontSize, 15)
        XCTAssertEqual(again.maxImagesPerRequest, 7)
        XCTAssertEqual(again.shield.customTerms, ["Acme"])
    }

    func testEverySettingStillRoundTrips() {
        let store = defaults(), secrets = MemorySecretStore()
        let config = AppConfig(defaults: store, secrets: secrets)
        config.preset = PermissionPreset.fullAccess.rawValue
        config.recentProjects = ["/a", "/b"]
        config.additionalFolders = ["/a": ["/c"]]
        config.disabledSkills = ["x", "y"]
        config.sessionSkills = ["chat": SessionSkillSelection(pinned: ["s"], auto: false)]
        config.sidebarCollapsed = ["/a"]
        config.editorPane = .always
        config.windowLayout = .vscode
        config.turnStyle = .conversational
        config.learnedImageLimits = ["r": 3]
        config.apiServerPort = 9000
        config.subagentsUsePrimary = false
        config.shield.emails = false

        let again = AppConfig(defaults: store, secrets: secrets)
        XCTAssertEqual(again.preset, PermissionPreset.fullAccess.rawValue)
        XCTAssertEqual(again.recentProjects, ["/a", "/b"])
        XCTAssertEqual(again.additionalFolders, ["/a": ["/c"]])
        XCTAssertEqual(again.disabledSkills, ["x", "y"])
        XCTAssertEqual(again.sessionSkills["chat"], SessionSkillSelection(pinned: ["s"], auto: false))
        XCTAssertEqual(again.sidebarCollapsed, ["/a"])
        XCTAssertEqual(again.editorPane, .always)
        XCTAssertEqual(again.windowLayout, .vscode)
        XCTAssertEqual(again.turnStyle, .conversational)
        XCTAssertEqual(again.learnedImageLimits, ["r": 3])
        XCTAssertEqual(again.apiServerPort, 9000)
        XCTAssertFalse(again.subagentsUsePrimary)
        XCTAssertFalse(again.shield.emails)
    }

    func testTheTermsBoxCommitsTrimmedNonEmptyLines() {
        XCTAssertEqual(SensitiveDataSection.lines("  Acme \n\n Bluebird\n   \n"), ["Acme", "Bluebird"])
        XCTAssertEqual(SensitiveDataSection.lines(""), [])
    }

    // MARK: Guardian

    func testThePushedPromptListKeepsOnlyTheNewest() {
        let ids = (0..<(GuardianService.pushedCap + 5)).map { "p\($0)" }
        let capped = GuardianService.capped(ids)
        XCTAssertEqual(capped.count, GuardianService.pushedCap)
        XCTAssertEqual(capped.first, "p5")
        XCTAssertEqual(capped.last, ids.last)
        XCTAssertEqual(GuardianService.capped(["a", "b"]), ["a", "b"])
    }

    func testAProjectUploadSkipsBuildFoldersAndBigFiles() throws {
        let project = dir.appendingPathComponent("app", isDirectory: true)
        let fm = FileManager.default
        for folder in ["src", "node_modules/pkg", ".git/objects", ".build/debug", "src/nested/__pycache__"] {
            try fm.createDirectory(at: project.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try "main".write(to: project.appendingPathComponent("src/main.swift"), atomically: true, encoding: .utf8)
        try "readme".write(to: project.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "dep".write(to: project.appendingPathComponent("node_modules/pkg/index.js"), atomically: true, encoding: .utf8)
        try "obj".write(to: project.appendingPathComponent(".git/objects/x"), atomically: true, encoding: .utf8)
        try "bin".write(to: project.appendingPathComponent(".build/debug/out"), atomically: true, encoding: .utf8)
        try "pyc".write(to: project.appendingPathComponent("src/nested/__pycache__/a.pyc"), atomically: true, encoding: .utf8)
        try String(repeating: "x", count: GuardianSettings.maxUploadBytes + 1)
            .write(to: project.appendingPathComponent("src/huge.txt"), atomically: true, encoding: .utf8)

        let files = GuardianSettings.projectFiles(in: project)
        XCTAssertEqual(Set(files.keys), ["src/main.swift", "README.md"])
        XCTAssertEqual(files["src/main.swift"], "main")
    }

    func testDepositReadsEachSkillFolder() throws {
        let skills = dir.appendingPathComponent("skills", isDirectory: true)
        let one = skills.appendingPathComponent("deploy", isDirectory: true)
        try FileManager.default.createDirectory(at: one, withIntermediateDirectories: true)
        try "---\nname: deploy\ndescription: Ship it\n---\nSteps".write(to: one.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let found = try XCTUnwrap(GuardianSettings.readSkills(in: skills))
        XCTAssertEqual(found.map(\.id), ["deploy"])
        XCTAssertEqual(found.first?.description, "description: Ship it")
        XCTAssertEqual(found.first?.files.keys.sorted(), ["SKILL.md"])
        XCTAssertNil(GuardianSettings.readSkills(in: dir.appendingPathComponent("none")))

        let target = dir.appendingPathComponent("imported", isDirectory: true)
        XCTAssertEqual(try GuardianSettings.writeSkills([("deploy", ["SKILL.md": "x", "ref/a.md": "y"]), ("", [:])], into: target), 1)
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("deploy/ref/a.md"), encoding: .utf8), "y")
    }

    // MARK: Prompt history

    func testThePromptLedgerCountsChangesAndKeepsSearchCurrent() {
        let store = PromptHistoryStore(fileURL: nil)
        let start = store.changeCount
        store.add(PromptHistoryRecord(chatID: "c1", chatTitle: "Login bug", mode: .chat, text: "Fix the zebra crash", turnID: "t1"))
        store.add(PromptHistoryRecord(chatID: "c2", chatTitle: "Other", mode: .code, text: "Rename things"))
        XCTAssertEqual(store.changeCount, start + 2)
        XCTAssertEqual(store.search(query: "zebra").map(\.chatID), ["c1"])
        XCTAssertEqual(store.search(query: "login zebra").map(\.chatID), ["c1"], "title and text together")

        let before = store.changeCount
        store.retitle(chatID: "c1", title: "Payments")
        XCTAssertEqual(store.changeCount, before + 1)
        XCTAssertTrue(store.search(query: "login").isEmpty, "the cached search text follows the new title")
        XCTAssertEqual(store.search(query: "payments").map(\.chatID), ["c1"])

        let unchanged = store.changeCount
        store.retitle(chatID: "c1", title: "Payments")
        store.finish(turnID: "nope", outcome: .stopped, duration: nil)
        XCTAssertEqual(store.changeCount, unchanged, "nothing changed, nothing to re-read")
        store.finish(turnID: "t1", outcome: .completed(evidence: 1), duration: 3)
        XCTAssertEqual(store.changeCount, unchanged + 1)

        XCTAssertEqual(store.search(query: "").map(\.chatID), ["c2", "c1"], "newest first")
        XCTAssertEqual(store.search(query: "", limit: 1).map(\.chatID), ["c2"])
        XCTAssertEqual(store.search(query: "", mode: .chat).map(\.chatID), ["c1"])
    }

    func testTheLedgerDropsOldRecordsFromItsSearchCache() {
        let store = PromptHistoryStore(fileURL: nil, capacity: 2)
        store.add(PromptHistoryRecord(chatID: "a", chatTitle: "A", mode: .chat, text: "first apple"))
        XCTAssertEqual(store.search(query: "apple").count, 1)
        store.add(PromptHistoryRecord(chatID: "b", chatTitle: "B", mode: .chat, text: "second"))
        store.add(PromptHistoryRecord(chatID: "c", chatTitle: "C", mode: .chat, text: "third"))
        XCTAssertTrue(store.search(query: "apple").isEmpty)
        XCTAssertEqual(store.count, 2)
    }

    // MARK: Chat archive

    func testArchiveSearchUsesItsCacheAndStopsWhenCancelled() async throws {
        let log = ConversationLog(dir: dir.appendingPathComponent("conversations"))
        log.writeDelay = 0
        let archive = ChatArchive(directory: dir.appendingPathComponent("archive"))
        log.upsert(id: "c1", cwd: "/code/app", title: "Fix login", preset: nil)
        log.recordItem("c1", kind: "user", text: "the Zebra word", toolName: nil, argSummary: nil, output: nil, isError: false)
        log.flush(wait: true)
        archive.archive("c1", from: log, reason: "x")
        await archive.pendingWrite?.value
        let chats = archive.chats

        XCTAssertEqual(ChatArchive.search("zebra", in: chats).map(\.id), ["c1"])
        XCTAssertEqual(ChatArchive.search("zebra", in: chats).map(\.id), ["c1"], "the same from the cache")
        XCTAssertEqual(ChatArchive.search("login", in: chats).map(\.id), ["c1"])
        XCTAssertTrue(ChatArchive.search("absent", in: chats).isEmpty)
        let found = await ChatArchive.matching("zebra", in: chats)
        XCTAssertEqual(found.map(\.id), ["c1"])

        let cancelled = Task.detached { () -> [ArchivedChat] in
            withUnsafeCurrentTask { $0?.cancel() }
            return ChatArchive.search("zebra", in: chats)
        }
        let none = await cancelled.value
        XCTAssertTrue(none.isEmpty, "a cancelled search stops")
    }

    // MARK: Vault

    func testTheVaultSortsAndSearchesAsBefore() throws {
        let vault = CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore())
        _ = try vault.add(name: "zeta_KEY", value: "1", tags: ["prod"])
        _ = try vault.add(name: "Alpha_token", value: "2", kind: .token)
        _ = try vault.add(name: "beta", value: "3", description: "GitHub deploy key")
        XCTAssertEqual(vault.all.map(\.name), ["Alpha_token", "beta", "zeta_KEY"])
        XCTAssertEqual(vault.search("").map(\.name), ["Alpha_token", "beta", "zeta_KEY"])
        XCTAssertEqual(vault.search("github, deploy").map(\.name), ["beta"])
        XCTAssertEqual(vault.search("PROD").map(\.name), ["zeta_KEY"])
        XCTAssertEqual(CredentialVault.searchWords(" A, b  c"), ["a", "b", "c"])
    }

    // MARK: Memory

    func testTheDayStampIsTheLocalDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let date = calendar.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 23, minute: 59))!
        XCTAssertEqual(HarnessMemory.dayStamp(date), "2026-03-07")
    }

    func testTheTimelineGroupsCarryTheirTimeLabels() {
        let now = Date()
        let entries = [
            MemoryEntry(text: "a", rawLine: "- a", prefix: "- ", fileName: "MEMORY.md", lineIndex: 0, durable: true,
                        at: now, exactTime: true, day: nil, imported: false, source: nil),
            MemoryEntry(text: "b", rawLine: "- b", prefix: "- ", fileName: "MEMORY.md", lineIndex: 1, durable: true,
                        at: nil, exactTime: false, day: nil, imported: false, source: nil),
        ]
        let groups = MemoryTimelineView.groups(entries, now: now)
        XCTAssertEqual(groups.map(\.title), ["Today", "Undated"])
        XCTAssertEqual(groups[0].rows.first?.time, now.formatted(date: .omitted, time: .shortened))
        XCTAssertEqual(groups[1].rows.first?.time, "—")
    }

    // MARK: Model servers

    func testAnUnchangedStatusPollDoesNotRedrawTheBox() async throws {
        SparkSwapperClient.protocolClassesForTesting = [FakeSwapper.self]
        defer { SparkSwapperClient.protocolClassesForTesting = nil }
        let body = #"{"version":"2.2.0","platform":"nvidia-gb10","hostname":"spark","active":"flash","busy":false,"job":null,"models":{"flash":{"key":"flash","title":"Flash","context":262144,"served_id":"flash","running":true,"healthy":true,"installed":true,"order":1}}}"#
        FakeSwapper.reset { path in path == "/api/status" ? .json(200, body) : .json(404, "{}") }
        let config = AppConfig(defaults: defaults(), secrets: MemorySecretStore())
        let transport = AppTransport(config: config, log: ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true)),
                                     queueFile: dir.appendingPathComponent("task-queue.json"),
                                     skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support")),
                                     vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
        defer { transport.stopAll() }
        let spark = SparkController(config: config, transport: transport, defaults: defaults(), secrets: MemorySecretStore())
        let box = spark.add(SwapperConnection(name: "Spark", url: "https://box.test:8999", auth: .token), secret: "sst_x")
        await spark.refresh(box)
        XCTAssertTrue(box.isOnline)

        let changed = TestSwitch()
        withObservationTracking {
            _ = box.status
            _ = box.lastError
            _ = box.failures
            _ = box.untrustedFingerprint
            _ = box.refreshing
        } onChange: {
            changed.set(true)
        }
        await spark.refresh(box, silent: true)
        XCTAssertFalse(changed.isOn, "nothing changed on the box, so nothing watching it is redrawn")
        await spark.refreshAll(silent: true)
        XCTAssertFalse(changed.isOn)
        XCTAssertNotNil(spark.lastRefreshAll)
        XCTAssertNotNil(box.lastAnsweredText())

        // A box that stops answering is still noticed.
        FakeSwapper.reset { _ in .unreachable }
        await spark.refresh(box, silent: true)
        XCTAssertTrue(changed.isOn)
        XCTAssertFalse(box.isOnline)
    }
}
