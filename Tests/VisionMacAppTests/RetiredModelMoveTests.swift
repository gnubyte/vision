import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// A saved route on a model its service retired moves to the replacement when the settings load, and keeps what was
/// stored under its old identity: its API key, and being the main model.
@MainActor
final class RetiredModelMoveTests: XCTestCase {
    func testARouteOnARetiredModelKeepsItsKeyAndStaysTheMainModel() throws {
        let (defaults, suite) = throwawayDefaults("vision-retired-move")
        let old = ProviderProfile(kind: .openAICompat, name: "Kimi Code", baseURL: "https://api.kimi.ai/coding/v1",
                                  model: "k3")
        let other = ProviderProfile(kind: .openAI, name: "OpenAI", baseURL: "https://api.openai.com/v1", model: "gpt")
        defaults.set(try JSONEncoder().encode([old, other]), forKey: "providers.v2")
        defaults.set(old.routeID, forKey: "activeModel.v2")
        let secrets = MemorySecretStore()
        secrets.write("sk-test-kimi", service: AppIdentity.KeychainService.provider, account: old.routeID)

        let config = AppConfig(defaults: defaults, secrets: secrets)
        let moved = try XCTUnwrap(config.providers.first { $0.name == "Kimi Code" })
        XCTAssertEqual(moved.model, "k3.1-pro")
        XCTAssertEqual(config.activeRoute, moved.routeID, "still the main model")
        XCTAssertEqual(config.apiKey(for: moved), "sk-test-kimi", "its key came with it")
        XCTAssertEqual(config.providers.map(\.name), ["Kimi Code", "OpenAI"], "nothing else moved")

        // Saved: the next launch reads the moved route and main model as they are.
        let again = AppConfig(defaults: ThrowawayDefaults.open(suite), secrets: secrets)
        XCTAssertEqual(again.providers.first?.model, "k3.1-pro")
        XCTAssertEqual(again.activeRoute, moved.routeID)
    }
}
