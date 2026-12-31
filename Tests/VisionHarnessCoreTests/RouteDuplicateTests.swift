import XCTest
@testable import VisionHarnessCore

/// Duplicating a route: every setting carried over, a name (and so an identity) of its own, no roles, no key on it.
final class RouteDuplicateTests: XCTestCase {
    private func full() -> ProviderProfile {
        var route = ProviderProfile(kind: .openAICompat, name: "Fireworks AI", baseURL: "https://api.fireworks.ai/inference/v1",
                                    apiKey: "fw_secret", model: "accounts/fireworks/models/glm-5p3", temperature: 0.4,
                                    maxOutputTokens: 8_000, contextWindow: 524_288, customHeaders: ["X-Org": "acme"],
                                    reasoningEffort: "high", vision: false, subagentWorker: true, subagentParallel: 3,
                                    pinnedCertificate: "3A:9F", enabled: false, backup: true, isPrivate: true,
                                    interactiveOnly: true, subagentModel: "accounts/fireworks/models/glm-5p3-flash")
        route.imagesPerRequest = 2
        route.guardianProxied = true
        return route
    }

    func testEverySettingIsCarriedOverUnderANewName() {
        let original = full()
        let copy = original.duplicate(among: [original])
        XCTAssertEqual(copy.name, "Fireworks AI copy")
        XCTAssertNotEqual(copy.routeID, original.routeID)
        XCTAssertEqual(copy.kind, original.kind)
        XCTAssertEqual(copy.baseURL, original.baseURL)
        XCTAssertEqual(copy.model, original.model)
        XCTAssertEqual(copy.temperature, 0.4)
        XCTAssertEqual(copy.maxOutputTokens, 8_000)
        XCTAssertEqual(copy.contextWindow, 524_288)
        XCTAssertEqual(copy.customHeaders, ["X-Org": "acme"])
        XCTAssertEqual(copy.thinking, .high)
        XCTAssertEqual(copy.vision, false)
        XCTAssertEqual(copy.imagesPerRequest, 2)
        XCTAssertEqual(copy.subagentParallel, 3)
        XCTAssertEqual(copy.pinnedCertificate, "3A:9F")
        XCTAssertEqual(copy.isPrivate, true, "an explicit privacy choice is kept")
        XCTAssertEqual(copy.interactiveOnly, true, "the plan's terms still apply")
        XCTAssertEqual(copy.guardianProxied, true)
    }

    func testTheCopyStartsLikeANewRouteWithoutRolesOrKey() {
        let copy = full().duplicate(among: [])
        XCTAssertNil(copy.apiKey, "the key lives in the Keychain, copied there separately")
        XCTAssertTrue(copy.isEnabled)
        XCTAssertNil(copy.enabled)
        XCTAssertFalse(copy.isSubagentWorker)
        XCTAssertFalse(copy.isBackup)
        XCTAssertNil(copy.subagentWorker)
        XCTAssertNil(copy.subagentModel, "a copy is there to try another model: its subagents use that one")
    }

    func testANoToSubagentsHoldsForTheCopyToo() {
        // The same account: a copy that is made the primary must not quietly allow what the user switched off.
        var route = full()
        route.subagentWorker = false
        let copy = route.duplicate(among: [route])
        XCTAssertEqual(copy.subagentWorker, false)
        XCTAssertFalse(copy.allowsSubagents(leading: true))
        route.subagentWorker = nil
        XCTAssertNil(route.duplicate(among: [route]).subagentWorker)
    }

    func testBedrockKeepsItsProfileAndRegion() {
        let bedrock = ProviderProfile(kind: .bedrock, name: "Bedrock", baseURL: "https://bedrock-runtime.us-east-1.amazonaws.com",
                                      model: "us.anthropic.claude", awsProfile: "vision-bedrock", awsRegion: "us-east-1")
        let copy = bedrock.duplicate(among: [bedrock])
        XCTAssertEqual(copy.awsProfile, "vision-bedrock")
        XCTAssertEqual(copy.awsRegion, "us-east-1")
        XCTAssertFalse(copy.isPrivateRoute)
    }

    func testCopiesCanKeepTheSameEndpointWhileTheirModelsStayDistinct() {
        let original = full()
        var other = original.duplicate(among: [original])
        other.model = "accounts/fireworks/models/kimi-k3"

        XCTAssertEqual(other.baseURL, original.baseURL)
        XCTAssertNotEqual(other.routeID, original.routeID)
        XCTAssertEqual(Set([original, other].map(\.routeID)).count, 2)

        // A provider nickname can also be reused deliberately: model alone is not the route identity, and neither is
        // name + endpoint. Both model entries remain addressable at the same endpoint.
        var sameNickname = original
        sameNickname.model = "accounts/fireworks/models/glm-5p3-flash"
        XCTAssertEqual(sameNickname.name, original.name)
        XCTAssertEqual(sameNickname.baseURL, original.baseURL)
        XCTAssertNotEqual(sameNickname.routeID, original.routeID)
    }

    func testNamesAreUniqueAndACopyOfACopyCountsOn() {
        let spark = ProviderProfile(kind: .openAICompat, name: "Spark", baseURL: "http://spark.local:8002/v1", model: "m")
        var routes = [spark]
        var names: [String] = []
        for _ in 0..<3 {
            let copy = spark.duplicate(among: routes)
            routes.append(copy)
            names.append(copy.name)
        }
        XCTAssertEqual(names, ["Spark copy", "Spark copy 2", "Spark copy 3"])
        XCTAssertEqual(Set(routes.map(\.routeID)).count, routes.count)
        XCTAssertEqual(routes[2].duplicate(among: routes).name, "Spark copy 4", "not “Spark copy 2 copy”")
        // A name taken by a route with another model still counts as taken.
        let other = ProviderProfile(kind: .openAICompat, name: "Box copy", baseURL: "http://b.local/v1", model: "other")
        XCTAssertEqual(ProviderProfile.copyName(for: "Box", among: [other]), "Box copy 2")
        XCTAssertEqual(ProviderProfile.copyName(for: "  ", among: []), "Copy")
    }
}
