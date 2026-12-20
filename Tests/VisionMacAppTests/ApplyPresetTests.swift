import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// The toolbar's preset applies to every chat, open ones included — full access used to reach only new chats, so
/// every chat already open kept asking.
@MainActor
final class ApplyPresetTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var transport: AppTransport!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-preset-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defaultsSuite = ThrowawayDefaults.suiteName("vision-preset-tests")
        let config = AppConfig(defaults: UserDefaults(suiteName: defaultsSuite)!, secrets: MemorySecretStore())
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1", model: "stub-model"))
        config.preset = PermissionPreset.workspaceWrite.rawValue
        transport = AppTransport(config: config, log: ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true)),
                                 queueFile: dir.appendingPathComponent("task-queue.json"),
                                 skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support")),
                                 vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
    }

    override func tearDown() async throws {
        if let defaultsSuite { ThrowawayDefaults.remove(defaultsSuite) }
        PromptHistoryStore.waitForWrites()
        try? FileManager.default.removeItem(at: dir)
        transport = nil
    }

    func testFullAccessReachesChatsAlreadyOpen() {
        let first = transport.newSession(cwd: nil, select: false)
        let second = transport.newSession(cwd: nil, preset: .plan, select: false)
        XCTAssertEqual(first.preset, .workspaceWrite)

        transport.applyPreset(.fullAccess)

        XCTAssertEqual(first.preset, .fullAccess)
        XCTAssertEqual(second.preset, .fullAccess)
        XCTAssertEqual(transport.config.asPreset, .fullAccess)
        // Saved with each chat, so a relaunch keeps it.
        XCTAssertEqual(transport.log.session(first.id)?.preset, PermissionPreset.fullAccess.rawValue)
        // And new chats start with it.
        XCTAssertEqual(transport.newSession(cwd: nil, select: false).preset, .fullAccess)
    }

    func testOtherPresetsApplyEverywhereToo() {
        let chat = transport.newSession(cwd: nil, select: false)
        transport.applyPreset(.fullAccess)
        transport.applyPreset(.plan)
        XCTAssertEqual(chat.preset, .plan)
        XCTAssertEqual(transport.config.asPreset, .plan)
    }

    func testFullAccessClearsQuestionsAlreadyShowing() {
        let chat = transport.newSession(cwd: nil, select: false)
        chat.pendingGates = [GateVM(id: "g1", name: "run_shell_command", detail: "rm -rf build")]
        transport.applyPreset(.fullAccess)
        XCTAssertTrue(chat.pendingGates.isEmpty)
    }
}

/// "Keep computer awake" holds its own activity for as long as the setting is on, separate from the one taken while
/// agents work, and lets go when it's turned off.
@MainActor
final class KeepComputerAwakeTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var transport: AppTransport!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-awake-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defaultsSuite = ThrowawayDefaults.suiteName("vision-awake-tests")
        let config = AppConfig(defaults: UserDefaults(suiteName: defaultsSuite)!, secrets: MemorySecretStore())
        transport = AppTransport(config: config, log: ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true)),
                                 queueFile: dir.appendingPathComponent("task-queue.json"),
                                 skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support")),
                                 vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
    }

    override func tearDown() async throws {
        transport.setKeepComputerAwake(false)
        if let defaultsSuite { ThrowawayDefaults.remove(defaultsSuite) }
        try? FileManager.default.removeItem(at: dir)
        transport = nil
    }

    func testTheSettingTakesAndReleasesItsHold() {
        XCTAssertFalse(transport.isHoldingComputerAwake)
        transport.setKeepComputerAwake(true)
        XCTAssertTrue(transport.isHoldingComputerAwake)
        XCTAssertTrue(transport.config.keepComputerAwake)
        // Asking for the display too takes a new hold with it.
        transport.setKeepComputerAwake(true, display: true)
        XCTAssertTrue(transport.isHoldingComputerAwake)
        XCTAssertTrue(transport.config.keepDisplayAwake)
        transport.setKeepComputerAwake(false)
        XCTAssertFalse(transport.isHoldingComputerAwake)
        XCTAssertFalse(transport.config.keepComputerAwake)
    }

    func testOptions() {
        let plain = AppTransport.keepAwakeOptions(display: false)
        XCTAssertTrue(plain.contains(.idleSystemSleepDisabled))
        XCTAssertFalse(plain.contains(.idleDisplaySleepDisabled))
        XCTAssertTrue(AppTransport.keepAwakeOptions(display: true).contains(.idleDisplaySleepDisabled))
    }

    func testSlashCommandParses() {
        XCTAssertEqual(SlashCommand.parse("/awake on"), .awake("on"))
        XCTAssertEqual(SlashCommand.parse("/awake"), .awake(nil))
        XCTAssertEqual(SlashCommand.parse("/caffeinate display"), .awake("display"))
        XCTAssertEqual(SlashCommand.parse("/periscope export"), .periscope("export"))
    }
}
