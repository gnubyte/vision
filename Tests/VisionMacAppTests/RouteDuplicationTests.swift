import XCTest
import VisionHarnessCore
@testable import VisionMacApp

/// Settings ▸ AI Models ▸ Duplicate: the copy sits below the original with its own Keychain item, and the original is
/// left exactly as it was.
@MainActor
final class RouteDuplicationTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() async throws {
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        suites = []
    }

    private func config(_ routes: [ProviderProfile], secrets: MemorySecretStore = MemorySecretStore()) -> AppConfig {
        let suite = "vision.duplicate.test.\(UUID().uuidString)"
        suites.append(suite)
        let config = AppConfig(defaults: UserDefaults(suiteName: suite)!, secrets: secrets)
        config.providers = routes
        config.activeRoute = routes.first?.routeID
        return config
    }

    private func route(_ name: String, model: String = "glm-5.3", backup: Bool = false) -> ProviderProfile {
        ProviderProfile(kind: .openAICompat, name: name, baseURL: "https://inference.do-ai.run/v1", model: model,
                        backup: backup ? true : nil)
    }

    func testTheCopyGoesBelowTheOriginalWithTheKeyCopied() throws {
        let c = config([route("DigitalOcean", backup: true), route("Spark")])
        let original = c.providers[0]
        c.setAPIKey("sk-do-secret", for: original)
        let copy = try XCTUnwrap(c.duplicateRoute(original))
        XCTAssertEqual(c.providers.map(\.name), ["DigitalOcean", "DigitalOcean copy", "Spark"])
        XCTAssertEqual(c.apiKey(for: copy), "sk-do-secret")
        XCTAssertEqual(c.apiKey(for: original), "sk-do-secret")
        XCTAssertEqual(c.activeRoute, original.routeID, "the primary stays the primary")
        XCTAssertTrue(c.providers[0].isBackup, "the original keeps its roles")
        XCTAssertFalse(c.providers[1].isBackup, "the copy has none")
        XCTAssertEqual(Set(c.providers.map(\.routeID)).count, 3)
    }

    func testTheKeysAreSeparateItems() throws {
        let c = config([route("DigitalOcean")])
        let original = c.providers[0]
        c.setAPIKey("sk-do-secret", for: original)
        let copy = try XCTUnwrap(c.duplicateRoute(original))
        // Removing the copy (as Remove does) leaves the original's key alone, and the other way round.
        c.removeProvider(copy)
        c.setAPIKey("", for: copy)
        XCTAssertEqual(c.apiKey(for: original), "sk-do-secret")
        let again = try XCTUnwrap(c.duplicateRoute(original))
        c.setAPIKey("sk-do-other", for: again)
        XCTAssertEqual(c.apiKey(for: original), "sk-do-secret")
    }

    func testEditingTheCopyLeavesTheOriginalAlone() throws {
        let c = config([route("DigitalOcean")])
        let original = c.providers[0]
        c.setAPIKey("sk-do-secret", for: original)
        let copy = try XCTUnwrap(c.duplicateRoute(original))
        // What the editor does with the copy: read its key when it opens, then on Save with a new model replace the
        // route in place and move the key to the new identity.
        let editorKey = c.apiKey(for: copy)
        var edited = copy
        edited.model = "kimi-k3"
        c.replace(copy, with: edited)
        c.setAPIKey("", for: copy)
        c.setAPIKey(editorKey, for: edited)
        XCTAssertEqual(c.providers.map(\.routeID), [original.routeID, edited.routeID])
        XCTAssertEqual(c.providers[0].model, "glm-5.3")
        XCTAssertEqual(c.apiKey(for: original), "sk-do-secret")
        XCTAssertEqual(c.apiKey(for: edited), "sk-do-secret")
    }

    func testNoKeyMeansNoKeyEvenIfARemovedRouteLeftOne() throws {
        let secrets = MemorySecretStore()
        let c = config([route("Spark")], secrets: secrets)
        // A key a route called "Spark copy" left behind.
        secrets.write("stale", service: AppIdentity.KeychainService.provider,
                      account: ProviderProfile.routeID(name: "Spark copy", model: "glm-5.3"))
        let copy = try XCTUnwrap(c.duplicateRoute(c.providers[0]))
        XCTAssertEqual(c.apiKey(for: copy), "")
    }

    func testARouteNotInTheListIsNotDuplicated() {
        let c = config([route("Spark")])
        XCTAssertNil(c.duplicateRoute(route("Elsewhere")))
        XCTAssertEqual(c.providers.count, 1)
    }

    func testTheCopySurvivesARestart() throws {
        let suite = "vision.duplicate.test.\(UUID().uuidString)"
        suites.append(suite)
        let secrets = MemorySecretStore()
        let c = AppConfig(defaults: UserDefaults(suiteName: suite)!, secrets: secrets)
        c.providers = [route("DigitalOcean")]
        c.setAPIKey("sk-do-secret", for: c.providers[0])
        let copy = try XCTUnwrap(c.duplicateRoute(c.providers[0]))
        let reloaded = AppConfig(defaults: UserDefaults(suiteName: suite)!, secrets: secrets)
        XCTAssertEqual(reloaded.providers.map(\.name), ["DigitalOcean", "DigitalOcean copy"])
        XCTAssertEqual(reloaded.apiKey(for: copy), "sk-do-secret")
    }
}
