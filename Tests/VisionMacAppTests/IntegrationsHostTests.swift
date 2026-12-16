import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// ElevenLabs and Meshy in the app: their keys go to the secret store and nowhere else, and a chat is offered (and
/// told about) an integration's tool exactly while its key is saved.
@MainActor
final class IntegrationsHostTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var secrets: MemorySecretStore!
    private var config: AppConfig!
    private var transport: AppTransport!
    private let meshyKey = "msy_host_test_0123456789"

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-integrations-host-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        OpenAIClient.protocolClassesForTesting = [FakeModelServer.self]
        FakeModelServer.reset { _, _ in .text("Done.") }
        defaultsSuite = ThrowawayDefaults.suiteName("vision-integrations-host")
        secrets = MemorySecretStore()
        config = AppConfig(defaults: UserDefaults(suiteName: defaultsSuite)!, secrets: secrets)
        config.activate(.init(kind: .openAICompat, name: "stub", baseURL: "http://stub.test/v1", model: "stub-model"))
        config.preset = PermissionPreset.workspaceWrite.rawValue
        config.computerToolsEnabled = false
        config.browserToolsEnabled = false
        transport = AppTransport(config: config, log: ConversationLog(dir: dir.appendingPathComponent("log", isDirectory: true)),
                                 queueFile: dir.appendingPathComponent("task-queue.json"),
                                 skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support", isDirectory: true)),
                                 vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
        transport.retryPolicy = RetryPolicy(delay: { _ in 0.02 })
    }

    override func tearDown() async throws {
        transport?.stopAll()
        try? await Task.sleep(nanoseconds: 50_000_000)
        OpenAIClient.protocolClassesForTesting = nil
        if let defaultsSuite { ThrowawayDefaults.remove(defaultsSuite) }
        PromptHistoryStore.waitForWrites()
        try? FileManager.default.removeItem(at: dir)
        transport = nil
        config = nil
    }

    private func ask(_ text: String, in vm: SessionVM) async throws {
        let before = vm.entries.filter { $0.message?.role == .assistant }.count
        transport.send(text, sessionID: vm.id)
        let deadline = Date().addingTimeInterval(15)
        while !(vm.entries.filter({ $0.message?.role == .assistant }).count > before && !vm.running) {
            if Date() > deadline { return XCTFail("no reply") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private var lastSystemPrompt: String { FakeModelServer.seen.last?.messages.first { $0["role"] == "system" }?["content"] ?? "" }

    func testAKeyIsKeptInTheSecretStoreOnlyAndSurvivesARelaunch() throws {
        XCTAssertEqual(config.configuredIntegrations, [])
        config.setIntegrationKey(meshyKey, for: .meshy)
        XCTAssertEqual(config.configuredIntegrations, [.meshy])
        XCTAssertEqual(secrets.read(service: AppIdentity.KeychainService.integrations, account: "meshy"), meshyKey)

        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        let everything = defaults.dictionaryRepresentation().map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
        XCTAssertFalse(everything.contains(meshyKey), "the key is never in the settings file")

        let again = AppConfig(defaults: defaults, secrets: secrets)
        XCTAssertEqual(again.configuredIntegrations, [.meshy], "read back from the secret store at launch")
        again.setIntegrationKey(nil, for: .meshy)
        XCTAssertEqual(again.configuredIntegrations, [])
        XCTAssertNil(secrets.read(service: AppIdentity.KeychainService.integrations, account: "meshy"))
    }

    func testAChatIsToldAboutAnIntegrationOnlyWhileItsKeyIsSaved() async throws {
        let project = dir.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let vm = transport.newSession(cwd: project.path)

        try await ask("hi", in: vm)
        XCTAssertFalse(lastSystemPrompt.contains("--- Integrations ---"), "no keys, no integration tools")

        config.setIntegrationKey(meshyKey, for: .meshy)
        try await ask("make me a chest", in: vm)
        XCTAssertTrue(lastSystemPrompt.contains("meshy_generate_3d"), "the engine is rebuilt with the Meshy tool")
        XCTAssertFalse(lastSystemPrompt.contains("elevenlabs_speech"))
        XCTAssertFalse(FakeModelServer.seen.contains { $0.messages.contains { ($0["content"] ?? "").contains(meshyKey) } },
                       "the key is never sent to the model")

        config.setIntegrationKey(nil, for: .meshy)
        try await ask("never mind", in: vm)
        XCTAssertFalse(lastSystemPrompt.contains("meshy_generate_3d"), "removing the key takes the tool away")
    }
}
