import XCTest
import VisionHarnessCore
@testable import VisionMacApp

/// "Allow subagents" on a provider, the primary included: what is stored, what a file from before it means, what the
/// settings say about it, and what the editor saves.
@MainActor
final class ProviderSubagentsTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() async throws {
        for suite in suites { ThrowawayDefaults.remove(suite) }
        suites = []
    }

    private func defaults() -> UserDefaults {
        let suite = ThrowawayDefaults.suiteName("vision.subagents.test")
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    /// The first route leads.
    private func config(_ routes: [ProviderProfile], defaults: UserDefaults? = nil) -> AppConfig {
        let config = AppConfig(defaults: defaults ?? self.defaults(), secrets: MemorySecretStore())
        config.providers = routes
        config.activeRoute = routes.first?.routeID
        return config
    }

    private func spark(_ name: String, host: String, allowed: Bool? = nil) -> ProviderProfile {
        ProviderProfile(kind: .openAICompat, name: name, baseURL: "http://\(host):8002/v1", model: "qwen3.8",
                        subagentWorker: allowed)
    }

    private func hosted(_ name: String = "OpenRouter", allowed: Bool? = nil) -> ProviderProfile {
        ProviderProfile(kind: .openRouter, name: name, baseURL: "https://openrouter.ai/api/v1", model: "z-ai/glm-4.6",
                        subagentWorker: allowed)
    }

    private func bedrock(allowed: Bool? = nil) -> ProviderProfile {
        ProviderProfile(kind: .bedrock, name: "Amazon Bedrock", baseURL: "https://bedrock-runtime.us-east-1.amazonaws.com",
                        model: "amazon.nova-pro-v1:0", awsProfile: "vision-bedrock", awsRegion: "us-east-1",
                        subagentWorker: allowed)
    }

    // MARK: What is stored

    func testRoutesFromBeforeTheSettingBehaveAsTheyDid() {
        let store = defaults()
        let old = """
            [{"kind":"openAICompat","name":"Spark","baseURL":"http://spark:8002/v1","model":"qwen"},
             {"kind":"openAICompat","name":"Spark 2","baseURL":"http://spark2:8002/v1","model":"qwen","subagentWorker":true},
             {"kind":"openAICompat","name":"Spare","baseURL":"http://spare:8002/v1","model":"qwen"}]
            """
        store.set(Data(old.utf8), forKey: "providers.v2")
        store.set("Spark|qwen", forKey: "activeModel.v2")
        let c = AppConfig(defaults: store, secrets: MemorySecretStore())
        XCTAssertNil(c.providers[0].subagentWorker, "nobody chose: nothing is written for them")
        XCTAssertNil(c.providers[0].subagentModel)
        XCTAssertTrue(c.mainTakesSubagents, "a primary nobody decided about takes subagents, as before")
        XCTAssertFalse(c.allowsSubagents(c.providers[2]), "and a spare doesn't")
        XCTAssertEqual(c.subagentRoutes.map(\.name), ["Spark 2", "Spark"])
        XCTAssertEqual(c.providers.map { c.subagentLimit($0) }, [4, 2, 2])
    }

    func testANoIsRememberedAcrossARestart() {
        let store = defaults()
        let first = config([spark("Spark 1", host: "spark1.local")], defaults: store)
        first.setSubagentWorker(first.providers[0].routeID, false)
        first.setSubagentModel(first.providers[0].routeID, "small")
        XCTAssertFalse(first.mainTakesSubagents)
        XCTAssertTrue(first.subagentRoutes.isEmpty)

        let second = AppConfig(defaults: store, secrets: MemorySecretStore())
        XCTAssertEqual(second.providers.first?.subagentWorker, false)
        XCTAssertEqual(second.providers.first?.subagentModel, "small")
        XCTAssertFalse(second.mainTakesSubagents)
    }

    func testAProviderTheUserSaidNoToStaysOffSubagentsWhoeverLeads() {
        let c = config([spark("Spark 1", host: "spark1.local", allowed: false), spark("Spark 2", host: "spark2.local", allowed: true),
                        spark("Spark 3", host: "spark3.local", allowed: false)])
        // Stepping down: a fleet keeps the old primary as a helper, unless the user turned that off.
        c.makeMain(c.providers[1].routeID)
        XCTAssertEqual(c.providers[0].subagentWorker, false)
        XCTAssertTrue(c.workerRoutes.isEmpty)
        // Taking the lead: a primary runs subagents unless the user turned that off.
        c.makeMain(c.providers[2].routeID)
        XCTAssertFalse(c.mainTakesSubagents)
        XCTAssertEqual(c.subagentRoutes.map(\.name), ["Spark 2"])
    }

    func testThePrimaryIsOverflowOnlyWhenItMayBe() {
        let c = config([spark("Spark 1", host: "spark1.local"), spark("Spark 2", host: "spark2.local", allowed: true)])
        XCTAssertEqual(c.subagentRoutes.map(\.name), ["Spark 2", "Spark 1"])
        c.subagentsUsePrimary = false
        XCTAssertEqual(c.subagentRoutes.map(\.name), ["Spark 2"])
        c.setSubagentWorker(c.providers[1].routeID, false)
        XCTAssertEqual(c.subagentRoutes.map(\.name), ["Spark 1"], "with nobody else, the switch for overflow means nothing")
    }

    func testAModelForSubagentsIsKeptOnlyWhenItIsAnotherOne() {
        let c = config([hosted()])
        let id = c.providers[0].routeID
        c.setSubagentModel(id, "  z-ai/glm-4.6-air ")
        XCTAssertEqual(c.providers[0].subagentModel, "z-ai/glm-4.6-air")
        c.setSubagentModel(id, "z-ai/glm-4.6")
        XCTAssertNil(c.providers[0].subagentModel, "the route's own model is no other model")
        c.setSubagentModel(id, "z-ai/glm-4.6-air")
        c.setSubagentModel(id, "")
        XCTAssertNil(c.providers[0].subagentModel)
        XCTAssertEqual(c.activeRoute, id, "and the route is still the same route")
    }

    func testAGuideThatSavesARouteAgainKeepsItsSubagentSettings() {
        var known = hosted(allowed: false)
        known.subagentParallel = 3
        known.subagentModel = "z-ai/glm-4.6-air"
        let c = config([known])
        let (route, isNew) = c.saveGuided(hosted(), key: "k", privacyChosen: false, isSame: { _ in true })
        XCTAssertFalse(isNew)
        XCTAssertEqual(route.subagentWorker, false)
        XCTAssertEqual(route.subagentParallel, 3)
        XCTAssertEqual(route.subagentModel, "z-ai/glm-4.6-air")
    }

    // MARK: What the settings say

    func testTheCardSaysWhereSubagentsRunWithASingleProviderToo() throws {
        let c = config([spark("Spark 1", host: "spark1.local")])
        var summary = try XCTUnwrap(c.subagentSummary)
        XCTAssertEqual(summary.headline, "Subagents run on Spark 1, next to the chat, up to 4 at a time")
        XCTAssertNil(summary.offer)
        XCTAssertNil(summary.cost, "your own hardware sends no bill")

        c.setSubagentParallel(c.providers[0].routeID, 1)
        c.setSubagentModel(c.providers[0].routeID, "small")
        summary = try XCTUnwrap(c.subagentSummary)
        XCTAssertEqual(summary.headline, "Subagents run on Spark 1 with small, next to the chat, one at a time")

        c.setSubagentWorker(c.providers[0].routeID, false)
        summary = try XCTUnwrap(c.subagentSummary)
        XCTAssertEqual(summary.headline, "Subagents are off")
        XCTAssertEqual(summary.offer?.routeID, c.providers[0].routeID, "one click allows them on the primary")

        XCTAssertNil(config([]).subagentSummary)
    }

    func testTheCardCountsTheOthersAndThePrimaryAsOverflow() throws {
        let c = config([spark("Spark 1", host: "spark1.local"), spark("Spark 2", host: "spark2.local", allowed: true),
                        bedrock(allowed: true)])
        var summary = try XCTUnwrap(c.subagentSummary)
        XCTAssertEqual(summary.headline, "Spark 1 leads · subagents run on 2 other models first, up to 8 at a time")
        XCTAssertEqual(summary.cost, "Subagents on Amazon Bedrock are billed to your AWS account: more at once, a faster bill.")

        c.setSubagentWorker(c.providers[0].routeID, false)
        summary = try XCTUnwrap(c.subagentSummary)
        XCTAssertEqual(summary.headline, "Spark 1 leads · subagents run on 2 other models, up to 4 at a time")
    }

    func testAChatOnlyPrimaryIsNotOfferedAsAPlaceForSubagents() throws {
        let guardian = ProviderProfile(kind: .guardian, name: "Guardian", baseURL: "https://guardian.test/v1", model: "person:ada",
                                       subagentWorker: true)
        let c = config([guardian])
        XCTAssertTrue(guardian.isGuardianChatOnly)
        XCTAssertFalse(c.allowsSubagents(guardian), "whatever is stored on it")
        let summary = try XCTUnwrap(c.subagentSummary)
        XCTAssertEqual(summary.headline, "Subagents are off")
        XCTAssertNil(summary.offer)
    }

    func testPlansAndBillsAreMentionedOnlyWhereThereIsOne() {
        XCTAssertNil(AppConfig.subagentCost(of: [spark("Spark 1", host: "spark1.local")]))
        XCTAssertEqual(AppConfig.subagentCost(of: [spark("Spark 1", host: "spark1.local"), hosted()]),
                       "More subagents at once use up the plan or the bill faster: OpenRouter.")
        var plan = hosted("Qwen Coding Plan")
        plan.interactiveOnly = true
        XCTAssertEqual(AppConfig.subagentCost(of: [plan]), "More subagents at once use up your plan faster: Qwen Coding Plan.")
    }

    func testTheNumbersOfferedStayWithinWhatTheServerTakes() {
        var route = spark("Spark 1", host: "spark1.local")
        XCTAssertEqual(AppConfig.subagentChoices(for: route, leading: true).last, 16)
        route.maxParallelRequests = 3
        XCTAssertEqual(AppConfig.subagentChoices(for: route, leading: true), [1, 2, 3])
        route.maxParallelRequests = nil
        route.subagentParallel = 9
        XCTAssertTrue(AppConfig.subagentChoices(for: route, leading: true).contains(9), "the number that holds is always there")
    }

    func testTheModelMenuListsTheOthersTheServerHas() {
        var route = hosted()
        XCTAssertEqual(AppConfig.subagentModelChoices(for: route, served: ["z-ai/glm-4.6", "a", "b"]), ["a", "b"])
        route.subagentModel = "typed-by-hand"
        XCTAssertEqual(AppConfig.subagentModelChoices(for: route, served: ["z-ai/glm-4.6", "a"]), ["typed-by-hand", "a"])
        XCTAssertEqual(AppConfig.subagentModelChoices(for: route, served: []), ["typed-by-hand"])
    }

    // MARK: The editor

    func testTheEditorSavesWhatWasChosenForSubagentsAndNothingWhereNothingWas() {
        var draft = hosted()
        draft.name = " OpenRouter "
        draft.apiKey = "secret"
        var saved = ProviderEditor.tidied(draft)
        XCTAssertEqual(saved.name, "OpenRouter")
        XCTAssertNil(saved.apiKey, "the key goes to the Keychain")
        XCTAssertNil(saved.subagentWorker)
        XCTAssertNil(saved.subagentModel)

        draft.subagentWorker = false
        draft.subagentParallel = 6
        draft.subagentModel = " z-ai/glm-4.6-air"
        saved = ProviderEditor.tidied(draft)
        XCTAssertEqual(saved.subagentWorker, false)
        XCTAssertEqual(saved.subagentParallel, 6)
        XCTAssertEqual(saved.subagentModel, "z-ai/glm-4.6-air")

        draft.subagentModel = "  "
        XCTAssertNil(ProviderEditor.tidied(draft).subagentModel)
        draft.subagentModel = draft.model
        XCTAssertNil(ProviderEditor.tidied(draft).subagentModel, "the same model again is the same as none")
    }

    // MARK: Route identity and display names

    func testSameProviderEndpointCanLeadWithEitherOfTwoModels() {
        let first = hosted("My provider")
        var second = first
        second.model = "z-ai/glm-4.6-air"
        let c = config([first, second])

        XCTAssertEqual(c.providers.count, 2, "the same nickname and endpoint do not collapse different models")
        XCTAssertEqual(Set(c.providers.map(\.routeID)).count, 2)
        c.makeMain(second.routeID)
        XCTAssertEqual(c.mainRoute, second)
        XCTAssertEqual(c.activeProvider?.model, second.model)
        c.makeMain(first.routeID)
        XCTAssertEqual(c.mainRoute, first)
        XCTAssertEqual(c.activeProvider?.model, first.model)

        var sameModelAnotherNickname = first
        sameModelAnotherNickname.name = "Overflow provider"
        XCTAssertNotEqual(sameModelAnotherNickname.routeID, first.routeID, "the model id alone is not route identity")
    }

    func testModelLabelsPutTheNicknameFirstAndTheLiveModelSecond() {
        var route = hosted("Work provider")
        XCTAssertEqual(route.displayName, "Work provider")
        var label = route.displayLabel()
        XCTAssertEqual(label.title, "Work provider")
        XCTAssertEqual(label.model, "z-ai/glm-4.6")
        XCTAssertEqual(label.combined, "Work provider · z-ai/glm-4.6")

        label = route.displayLabel(resolvedModel: "server/model-now-serving")
        XCTAssertEqual(label.title, "Work provider")
        XCTAssertEqual(label.model, "server/model-now-serving", "a live server id replaces the stale configured one")
        XCTAssertEqual(route.routeID, hosted("Work provider").routeID, "presentation never changes route identity")

        route.name = "z-ai/glm-4.6"
        XCTAssertNil(route.displayLabel().model, "do not repeat a nickname that is already the model id")
        route.name = "  "
        XCTAssertEqual(route.displayLabel().title, "z-ai/glm-4.6", "an unnamed route still has a useful label")
    }

    // MARK: Another model on the same provider

    func testAnotherModelDoesNotInheritWhatDescribesTheRoutesOwn() {
        var route = hosted()
        route.contextWindow = 50_000
        route.maxOutputTokens = 9_000
        route.reasoningEffort = "high"
        route.imagesPerRequest = 1
        route.vision = true
        route.customHeaders = ["X-Team": "a"]
        let other = AppTransport.subagentProfile(route, model: "z-ai/glm-4.6-air")
        XCTAssertEqual(other.model, "z-ai/glm-4.6-air")
        XCTAssertNil(other.contextWindow)
        XCTAssertNil(other.maxOutputTokens)
        XCTAssertNil(other.reasoningEffort)
        XCTAssertNil(other.imagesPerRequest)
        XCTAssertNil(other.vision)
        XCTAssertEqual(other.baseURL, route.baseURL)
        XCTAssertEqual(other.customHeaders, ["X-Team": "a"], "the same service, reached the same way")
    }

    func testAServerWithOneModelHasNoOtherToOffer() {
        XCTAssertFalse(AppTransport.serves(["small"], "small"))
        XCTAssertFalse(AppTransport.serves([], "small"))
        XCTAssertTrue(AppTransport.serves(["big", "vendor/small"], "small"))
        XCTAssertFalse(AppTransport.serves(["big", "bigger"], "small"))
    }

    // MARK: The bar above the composer

    func testTheBarDoesNotSaySubagentsWaitWhileTheyWorkOnTheOnlyServer() {
        func run(_ id: String, server: String? = nil, _ activity: String) -> AgentRun {
            AgentRun(id: id, description: id, agentType: "general", isBackground: false, startedAt: .now,
                     server: server, activity: activity)
        }
        // One provider: it isn't named, and only those without a place yet wait.
        XCTAssertEqual(SubagentsBar.summary([run("a", "thinking"), run("b", "grep: TODO")]), "")
        XCTAssertEqual(SubagentsBar.summary([run("a", "thinking"), run("b", "waiting for a free server"),
                                             run("c", "waiting for files another agent is changing")]), "waiting ×2")
        // Several: where they are, busiest first.
        XCTAssertEqual(SubagentsBar.summary([run("a", server: "Amazon Bedrock", "thinking"), run("b", server: "Spark 2", "thinking"),
                                             run("c", server: "Spark 2", "grep: TODO"), run("d", "waiting for a free server")]),
                       "Spark 2 ×2 · Amazon Bedrock · waiting")
    }

    // MARK: The prompt

    func testThePromptWithoutSubagentsKeepsBackgroundWork() {
        let full = AppTransport.defaultSystemPrompt
        XCTAssertTrue(full.contains(AppTransport.parallelWork))
        for word in ["`agent`", "`delegate`", "`files`", "`after`", "agent_status", "`process_start`", "`queue_task`"] {
            XCTAssertTrue(full.contains(word), word)
        }
        let without = AppTransport.withoutSubagents(full)
        XCTAssertFalse(without.lowercased().contains("subagent"))
        XCTAssertFalse(without.contains("`delegate`"))
        XCTAssertTrue(without.contains("Background work: Long-running programs go in `process_start`."), without)
        XCTAssertTrue(without.contains("`queue_task`"))
        XCTAssertTrue(without.contains("Rules that matter:"), "the rest is untouched")
    }
}
