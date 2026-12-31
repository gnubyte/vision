import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

@MainActor
private final class LiveWandaVoiceStub: WandaLocalVoiceControlling {
    var isInstalling = false
    func state(for engine: LocalVoiceEngine) -> LocalVoiceUIState {
        LocalVoiceUIState(ready: false, checking: false, installing: false, detail: "Not needed for this test", log: [])
    }
    func refresh(_ engine: LocalVoiceEngine, language: String) async {}
    func setup(_ engine: LocalVoiceEngine, language: String) {}
}

/// Opt-in loopback integration check. CI skips it; a local run injects Atomic's backend credential through the
/// environment without writing it to defaults, the Keychain, source, or logs. The default URL is Atomic's direct
/// loopback Splash server, not a public endpoint.
@MainActor
final class WandaLiveLocalTests: XCTestCase {
    func testAtomicQwenIsDiscoveredAndEmitsARealToolCall() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let key = environment["ATOMIC_TEST_API_KEY"], !key.isEmpty else {
            throw XCTSkip("Set ATOMIC_TEST_API_KEY for this opt-in local test")
        }
        let base = environment["ATOMIC_TEST_BASE_URL"] ?? "http://127.0.0.1:3829/v1"
        let suite = ThrowawayDefaults.suiteName("vision-wanda-live-local")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { ThrowawayDefaults.remove(suite) }
        let config = AppConfig(defaults: defaults, secrets: MemorySecretStore())
        let route = ProviderProfile(kind: .openAICompat, name: "Atomic Qwen4", baseURL: base,
                                    model: "atomic/qwen4-unsloth-text", reasoningEffort: ThinkingLevel.off.rawValue,
                                    isPrivate: true)
        config.providers = [route]
        let ordinaryRoute = config.activeRoute
        config.setAPIKey(key, for: route)

        let setup = WandaLocalSetup(config: config, voices: LiveWandaVoiceStub(), defaults: defaults)
        await setup.refresh()
        let recommendation = await setup.applyRecommendedModel()
        let choice = try XCTUnwrap(recommendation, setup.modelDetailLabel)
        XCTAssertEqual(choice.nickname, "Atomic Qwen4")
        XCTAssertEqual(choice.actualModel, route.model)
        XCTAssertTrue(choice.isPrivate)
        XCTAssertEqual(config.activeRoute, ordinaryRoute, "Wanda discovery never changes ordinary chats")
        XCTAssertNil(choice.resolvedRoute.apiKey, "the recommendation doesn't retain credentials")

        var keyed = choice.resolvedRoute
        keyed.apiKey = key
        let client = ProviderClients.make(keyed)
        let request = LLMRequest(
            systemPrompt: "You are Wanda. Use the supplied tool immediately when asked.",
            messages: [.user("Call list_windows exactly once now. Do not answer in prose.")],
            tools: [ListWindowsTool.spec], model: choice.actualModel,
            temperature: 0, maxTokens: 128, thinking: .off)
        var calls: [ToolCall] = []
        for try await event in client.stream(request) {
            if case .done(let finished, _, _, _) = event { calls = finished }
        }
        XCTAssertEqual(calls.map(\.name), ["list_windows"])
    }
}
