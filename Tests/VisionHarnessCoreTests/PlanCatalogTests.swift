import XCTest
@testable import VisionHarnessCore

/// The subscription and API plans: where each lives, its key, its models, its terms — and GLM's thinking.
final class PlanCatalogTests: XCTestCase {
    private func plan(_ id: String) -> SubscriptionPlan { PlanCatalog.plan(id)! }

    func testTheCatalogHasEveryPlanWithItsAddresses() {
        XCTAssertEqual(PlanCatalog.plans.map(\.id), ["zai-coding", "zai-api", "kimi-code", "moonshot-api", "deepseek-api", "openai",
                                                       "qwen-coding", "qwen-token", "qwen-api", "fireworks", "digitalocean"])
        XCTAssertEqual(Set(PlanCatalog.plans.map(\.id)).count, PlanCatalog.plans.count, "ids are unique")
        let expected: [String: [String]] = [
            "zai-coding": ["https://api.z.ai/api/coding/paas/v4", "https://open.bigmodel.cn/api/coding/paas/v4"],
            "zai-api": ["https://api.z.ai/api/paas/v4", "https://open.bigmodel.cn/api/paas/v4"],
            "kimi-code": ["https://api.kimi.ai/coding/v1", "https://api.kimi.com/coding/v1"],
            "moonshot-api": ["https://api.moonshot.ai/v1", "https://api.moonshot.cn/v1"],
            "deepseek-api": ["https://api.deepseek.com"],
            "openai": ["https://api.openai.com/v1"],
            "qwen-coding": ["https://coding-intl.dashscope.aliyuncs.com/v1", "https://coding.dashscope.aliyuncs.com/v1"],
            "qwen-token": ["https://token-plan.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1"],
            "qwen-api": ["https://dashscope-intl.aliyuncs.com/compatible-mode/v1", "https://dashscope.aliyuncs.com/compatible-mode/v1"],
            "fireworks": ["https://api.fireworks.ai/inference/v1"],
            "digitalocean": ["https://inference.do-ai.run/v1"],
        ]
        for (id, urls) in expected {
            XCTAssertEqual(plan(id).regions.map(\.baseURL), urls, id)
            XCTAssertEqual(plan(id).regions.first?.name, "International", id)
        }
        XCTAssertEqual(plan("zai-coding").name, "Z.ai — GLM Coding Plan")
        XCTAssertEqual(plan("zai-api").name, "Z.ai — pay-as-you-go API")
        XCTAssertEqual(plan("kimi-code").name, "Kimi Code (subscription)")
        XCTAssertEqual(plan("moonshot-api").name, "Moonshot (Kimi) — pay-as-you-go API")
        XCTAssertEqual(plan("deepseek-api").name, "DeepSeek — pay-as-you-go API")
        XCTAssertEqual(plan("openai").name, "OpenAI API")
        XCTAssertEqual(plan("qwen-coding").name, "Qwen — Alibaba Cloud Coding Plan")
        XCTAssertEqual(plan("qwen-token").name, "Qwen — Alibaba Cloud Token Plan")
        XCTAssertEqual(plan("qwen-api").name, "Qwen — Model Studio pay-as-you-go")
        XCTAssertEqual(plan("fireworks").name, "Fireworks AI — pay-as-you-go API")
        XCTAssertEqual(plan("digitalocean").name, "DigitalOcean — Gradient AI serverless inference")
    }

    func testWhereEachKeyComesFrom() {
        // A Coding Plan key in China comes from the Coding Plan page, not BigModel's pay-as-you-go key page.
        XCTAssertEqual(plan("zai-coding").regions.map(\.keyPage.absoluteString),
                       ["https://z.ai/manage-apikey/apikey-list", "https://bigmodel.cn/apikey/coding-plan-per"])
        XCTAssertEqual(plan("zai-api").regions.map(\.keyPage.absoluteString),
                       ["https://z.ai/manage-apikey/apikey-list", "https://open.bigmodel.cn/usercenter/apikeys"])
        XCTAssertEqual(plan("zai-coding").subscribeURL?.absoluteString, "https://z.ai/subscribe")
        XCTAssertEqual(plan("kimi-code").regions.map(\.keyPage.absoluteString),
                       ["https://www.kimi.ai/code/console", "https://www.kimi.com/code/console"])
        XCTAssertEqual(plan("kimi-code").subscribeURL?.absoluteString, "https://www.kimi.com/membership/pricing")
        // Moonshot's console moved to platform.kimi.ai; its API address didn't.
        XCTAssertEqual(plan("moonshot-api").regions.map(\.keyPage.absoluteString),
                       ["https://platform.kimi.ai/console/api-keys", "https://platform.moonshot.cn/console/api-keys"])
        XCTAssertEqual(plan("deepseek-api").regions.first?.keyPage.absoluteString, "https://platform.deepseek.com/api_keys")
        XCTAssertEqual(plan("openai").regions.first?.keyPage.absoluteString, "https://platform.openai.com/api-keys")
        XCTAssertEqual(plan("qwen-coding").regions.map(\.keyPage.absoluteString),
                       ["https://modelstudio.console.alibabacloud.com/ap-southeast-1/subscription/coding-plan",
                        "https://bailian.console.aliyun.com/cn-beijing/subscription/coding-plan"])
        XCTAssertEqual(plan("qwen-token").regions.first?.keyPage.absoluteString,
                       "https://modelstudio.console.alibabacloud.com/ap-southeast-1/subscription/token-plan/personal")
        XCTAssertEqual(plan("qwen-api").regions.map(\.keyPage.absoluteString),
                       ["https://modelstudio.console.alibabacloud.com/", "https://bailian.console.aliyun.com/"])
        XCTAssertEqual(plan("fireworks").regions.first?.keyPage.absoluteString, "https://app.fireworks.ai/settings/users/api-keys")
        XCTAssertEqual(plan("digitalocean").regions.first?.keyPage.absoluteString, "https://cloud.digitalocean.com/model-studio/manage-keys")
        XCTAssertEqual(plan("digitalocean").regions.first?.keyPlace, "Model Access Keys")
        for p in PlanCatalog.plans {
            let steps = p.keySteps(region: p.regions[0])
            XCTAssertTrue(steps.last?.contains("shown only once") == true, p.id)
            XCTAssertTrue(steps.first?.hasPrefix("Sign in") == true, p.id)
            for region in p.regions {
                XCTAssertEqual(region.keyPage.scheme, "https", "\(p.id) \(region.id)")
                XCTAssertTrue(region.baseURL.hasPrefix("https://"), "\(p.id) \(region.id)")
            }
        }
        // Alibaba sells the Coding Plan on one site internationally and another in China: each region says its own.
        let qwen = plan("qwen-coding")
        XCTAssertTrue(qwen.keySteps(region: qwen.regions[0])[1].contains("common-buy-intl.alibabacloud.com/coding-plan"))
        XCTAssertTrue(qwen.keySteps(region: qwen.regions[1])[1].contains("bailian.console.aliyun.com/cn-beijing/subscription/coding-plan"))
        let kimi = plan("kimi-code")
        XCTAssertTrue(kimi.keySteps(region: kimi.regions[0])[1].contains("www.kimi.com/membership/pricing"))
    }

    func testTheModelsRecommendedFirst() {
        XCTAssertEqual(plan("zai-coding").models.map(\.id), ["glm-5.4", "glm-5.3", "glm-5.3-flash"])
        XCTAssertEqual(plan("zai-api").models.map(\.id), ["glm-5.4", "glm-5.3", "glm-5.3-flash"])
        XCTAssertEqual(plan("zai-coding").recommended?.contextWindow, 1_000_000)
        XCTAssertTrue(plan("zai-coding").summary.contains("GLM-5.4"))
        // K3 and K3 256K retire on 18 December 2026; K3.1 Pro leads.
        XCTAssertEqual(plan("kimi-code").models.map(\.id), ["k3.1-pro", "k3.1-pro-highspeed", "kimi-for-coding", "kimi-for-coding-highspeed"])
        XCTAssertTrue(plan("kimi-code").summary.contains("K3.1 Pro"))
        // The K2 models are closed to new accounts and retire by the end of December 2026.
        XCTAssertEqual(plan("moonshot-api").models.map(\.id), ["kimi-k3.1-pro", "kimi-k3.1-pro-highspeed", "kimi-k3"])
        XCTAssertEqual(plan("deepseek-api").models.map(\.id), ["deepseek-v4-pro", "deepseek-flash"])
        // Only the models the Coding Plan supports today: anything else is an error.
        XCTAssertEqual(plan("qwen-coding").models.map(\.id),
                       ["qwen3.7-plus", "qwen3.6-plus", "qwen3.5-plus", "kimi-k2.5", "glm-5", "MiniMax-M2.5"])
        XCTAssertEqual(plan("qwen-coding").models.map(\.contextWindow),
                       [1_000_000, 1_000_000, 1_000_000, 262_144, 202_752, 196_608])
        XCTAssertEqual(plan("qwen-token").recommended?.id, "qwen4-max")
        XCTAssertEqual(plan("qwen-api").models.map(\.id), ["qwen3.7-plus"])
        XCTAssertTrue(plan("openai").models.isEmpty, "OpenAI's come from /models")
        XCTAssertEqual(FallbackContextWindow.limit(for: "glm-5.3"), 1_000_000)
        XCTAssertEqual(plan("fireworks").recommended?.id, "accounts/fireworks/models/glm-5p3")
        XCTAssertEqual(plan("digitalocean").recommended?.id, "glm-5.3")
    }

    func testFireworksAndDigitalOceanListTheirModelsWithKnownWindows() {
        for id in ["fireworks", "digitalocean", "deepseek-api"] {
            XCTAssertTrue(plan(id).listsModels, id)
            XCTAssertFalse(plan(id).isSubscription, id)
            XCTAssertFalse(plan(id).interactiveOnly, id)
            for model in plan(id).models {
                XCTAssertNotNil(model.contextWindow, model.id)
                // The gauge finds the same window from the id alone, as the saved route carries none.
                XCTAssertEqual(FallbackContextWindow.limit(for: model.id), model.contextWindow, model.id)
            }
        }
        XCTAssertTrue(plan("fireworks").models.allSatisfy { $0.id.hasPrefix("accounts/fireworks/models/") })
        // gpt-oss-120b left Fireworks' serverless list; Kimi K3.1 Pro and DeepSeek V4.1 Flash joined it.
        let fireworks = plan("fireworks").models.map(\.id)
        XCTAssertFalse(fireworks.contains("accounts/fireworks/models/gpt-oss-120b"))
        XCTAssertTrue(fireworks.contains("accounts/fireworks/models/kimi-k3p1-pro"))
        XCTAssertLessThan(fireworks.firstIndex(of: "accounts/fireworks/models/kimi-k3p1-pro")!,
                          fireworks.firstIndex(of: "accounts/fireworks/models/kimi-k3")!)
        XCTAssertTrue(fireworks.contains("accounts/fireworks/models/deepseek-v4p1-flash-1214"))
        XCTAssertEqual(FallbackContextWindow.limit(for: "accounts/deepseek-ai/models/deepseek-v4p1-flash"), 1_048_576)
        XCTAssertEqual(FallbackContextWindow.limit(for: "deepseek-r1:14b"), 65_536, "older DeepSeek windows are unchanged")
    }

    func testEveryModelWithAKnownWindowHasItInTheFallbackTableToo() {
        // The saved route carries only the model's id: the gauge must find the same window from it.
        for p in PlanCatalog.plans {
            XCTAssertEqual(Set(p.models.map(\.id)).count, p.models.count, "\(p.id): model ids are unique")
            for model in p.models {
                guard let window = model.contextWindow else { continue }
                XCTAssertEqual(FallbackContextWindow.limit(for: model.id), window, "\(p.id) \(model.id)")
            }
        }
    }

    func testTheirListsPutKnownModelsFirstAndDropWhatDoesntChat() {
        let listed = ["accounts/fireworks/models/llama-v3p1-8b-instruct", "accounts/fireworks/models/nomic-embed-text-v1.5",
                      "accounts/fireworks/models/kimi-k3", "accounts/fireworks/models/flux-1-dev-fp8",
                      "accounts/fireworks/models/glm-5p3", "accounts/fireworks/models/whisper-v3"]
        XCTAssertEqual(PlanCatalog.models(for: plan("fireworks"), listed: listed).map(\.id),
                       ["accounts/fireworks/models/glm-5p3", "accounts/fireworks/models/kimi-k3",
                        "accounts/fireworks/models/llama-v3p1-8b-instruct"])
        let offered = PlanCatalog.models(for: plan("digitalocean"), listed: ["anthropic-claude-opus-5.5", "openai-gpt-oss-120b", "glm-5.3"])
        XCTAssertEqual(offered.map(\.id), ["glm-5.3", "openai-gpt-oss-120b", "anthropic-claude-opus-5.5"])
        XCTAssertEqual(offered.first?.contextWindow, 1_000_000)
        XCTAssertEqual(PlanCatalog.models(for: plan("digitalocean"), listed: nil).map(\.id).first, "glm-5.3",
                       "without a list, the plan's own models")
        XCTAssertEqual(PlanCatalog.models(for: plan("fireworks"), listed: ["accounts/fireworks/models/nomic-embed-text-v1.5"]).map(\.id),
                       plan("fireworks").models.map(\.id), "a list with nothing that chats falls back to the plan's own")
    }

    func testOnlyAlibabasPlansAreInteractiveOnly() {
        XCTAssertEqual(PlanCatalog.plans.filter(\.interactiveOnly).map(\.id), ["qwen-coding", "qwen-token"])
        XCTAssertTrue(plan("qwen-coding").terms.contains("interactive"))
        XCTAssertTrue(plan("qwen-token").terms.contains("interactive"))
        XCTAssertEqual(plan("openai").terms,
                       "A ChatGPT Plus or Pro subscription doesn't include API access — the API is billed separately at platform.openai.com.")
        // Z.ai names the tools the Coding Plan may be used in, and Vision isn't one: the guide says so.
        XCTAssertTrue(plan("zai-coding").terms.contains("Vision isn't on that list"))
        XCTAssertTrue(plan("moonshot-api").terms.contains("$1"))
    }

    func testDeepSeekHasAnAPIAndSaysItHasNoPlan() {
        let deepseek = plan("deepseek-api")
        XCTAssertFalse(deepseek.isSubscription)
        XCTAssertTrue(deepseek.listsModels)
        XCTAssertFalse(deepseek.interactiveOnly)
        XCTAssertTrue(deepseek.summary.contains("no subscription"))
        XCTAssertTrue(deepseek.terms.contains("off-peak"))
        XCTAssertEqual(PlanCatalog.plans.filter { $0.provider == "DeepSeek" }.map(\.id), ["deepseek-api"],
                       "DeepSeek sells no coding plan, so there is no plan entry for one")
        XCTAssertEqual(deepseek.recommended?.contextWindow, 1_048_576)
        XCTAssertEqual(PlanCatalog.models(for: deepseek, listed: ["deepseek-flash", "deepseek-v4-pro"]).map(\.id),
                       ["deepseek-v4-pro", "deepseek-flash"])
    }

    func testEveryPlanRouteIsAnOnlineServiceAndNotPrivate() {
        for p in PlanCatalog.plans {
            for region in p.regions {
                let route = ProviderProfile(kind: .openAICompat, name: p.routeName, baseURL: region.baseURL, model: "m")
                XCTAssertFalse(route.isPrivateRoute, region.baseURL)
                XCTAssertFalse(route.isSelfHosted, region.baseURL)
                XCTAssertEqual(PlanCatalog.plan(for: route)?.id, p.id)
            }
        }
    }

    // MARK: Keys

    func testRecognisableKeyMistakesGetAHint() {
        XCTAssertTrue(PlanCatalog.keyProblem("sk-abc123def456", plan: plan("qwen-coding"))?.contains("sk-sp-") == true)
        XCTAssertNil(PlanCatalog.keyProblem("sk-sp-abc123def456", plan: plan("qwen-coding")))
        XCTAssertTrue(PlanCatalog.keyProblem("sk-sp-abc123", plan: plan("qwen-api"))?.contains("Coding Plan") == true)
        XCTAssertNil(PlanCatalog.keyProblem("sk-abc123", plan: plan("qwen-api")))
        XCTAssertNotNil(PlanCatalog.keyProblem("abc123", plan: plan("openai")))
        XCTAssertNil(PlanCatalog.keyProblem("sk-proj-abc", plan: plan("openai")))
        XCTAssertNotNil(PlanCatalog.keyProblem("sk-ab c", plan: plan("openai")), "a key broken by a space")
        XCTAssertNotNil(PlanCatalog.keyProblem("Bearer sk-abc", plan: plan("kimi-code")))
        XCTAssertNil(PlanCatalog.keyProblem("", plan: plan("kimi-code")))
        XCTAssertNil(PlanCatalog.keyProblem("  sk-kimi-abc \n", plan: plan("kimi-code")), "spaces around it are fine")
        XCTAssertNotNil(PlanCatalog.keyProblem("abc123", plan: plan("deepseek-api")))
        XCTAssertNil(PlanCatalog.keyProblem("sk-abc123", plan: plan("deepseek-api")))
        XCTAssertTrue(PlanCatalog.keyProblem("fpk_abc123", plan: plan("fireworks"))?.contains("Fire Pass") == true)
        XCTAssertNil(PlanCatalog.keyProblem("fw_abc123", plan: plan("fireworks")))
        // Coding Plan and Token Plan keys look alike: a pay-as-you-go route names both.
        let alike = PlanCatalog.keyProblem("sk-sp-abc123", plan: plan("qwen-api")) ?? ""
        XCTAssertTrue(alike.contains("Coding Plan") && alike.contains("Token Plan"), alike)
        XCTAssertTrue(PlanCatalog.keyProblem("sk-abc123", plan: plan("qwen-token"))?.contains("Token Plan key starts with sk-sp-") == true)
        XCTAssertNil(PlanCatalog.keyProblem("sk-sp-abc123", plan: plan("qwen-token")))
    }

    // MARK: Checking

    func testFailuresAreExplainedInPlainWords() {
        let kimi = plan("kimi-code"), intl = kimi.regions[0]
        XCTAssertEqual(PlanCatalog.explain(LLMError.http(401, "invalid key"), plan: kimi, region: intl),
                       "The key wasn't accepted — check it's a Kimi Code (subscription) key for the International region.")
        XCTAssertEqual(PlanCatalog.explain(LLMError.http(403, "only available for Coding Agents"), plan: kimi, region: intl),
                       PlanCatalog.kimiRestriction)
        XCTAssertTrue(PlanCatalog.kimiRestriction.contains("Moonshot"))
        XCTAssertTrue(PlanCatalog.explain(LLMError.http(429, "{}"), plan: kimi, region: intl)
            .hasPrefix("The plan's usage limit is used up for now"))
        XCTAssertTrue(PlanCatalog.explain(LLMError.connection("offline"), plan: kimi, region: intl)
            .contains("https://api.kimi.ai/coding/v1"))
        let zai = plan("zai-coding")
        XCTAssertEqual(PlanCatalog.explain(LLMError.http(401, ""), plan: zai, region: zai.regions[1]),
                       "The key wasn't accepted — check it's a Z.ai — GLM Coding Plan key for the China region. (A Coding Plan key works only on the coding address.)")
        let openai = plan("openai")
        XCTAssertEqual(PlanCatalog.explain(LLMError.http(500, #"{"error":{"message":"server melted"}}"#), plan: openai, region: openai.regions[0]),
                       "OpenAI API replied 500: server melted")
        let fireworks = plan("fireworks")
        XCTAssertEqual(PlanCatalog.explain(LLMError.http(401, ""), plan: fireworks, region: fireworks.regions[0]),
                       "The key wasn't accepted — check it's a Fireworks AI — pay-as-you-go API key.",
                       "a plan with one region doesn't talk about regions")
        let deepseek = plan("deepseek-api")
        XCTAssertEqual(PlanCatalog.explain(LLMError.http(402, "Insufficient Balance"), plan: deepseek, region: deepseek.regions[0]),
                       "DeepSeek — pay-as-you-go API says the account's balance has run out (402). Top it up, then try again.")
    }

    func testAKimiRefusalInAChatIsExplainedToo() {
        let kimi = ProviderProfile(kind: .openAICompat, name: "Kimi Code", baseURL: "https://api.kimi.ai/coding/v1", model: "kimi-for-coding")
        XCTAssertEqual(PlanCatalog.explainChatError(LLMError.http(403, "nope"), route: kimi), PlanCatalog.kimiRestriction)
        XCTAssertNil(PlanCatalog.explainChatError(LLMError.http(429, "slow down"), route: kimi))
        let other = ProviderProfile(kind: .openAI, name: "OpenAI", baseURL: "https://api.openai.com/v1", model: "gpt")
        XCTAssertNil(PlanCatalog.explainChatError(LLMError.http(403, "nope"), route: other))
    }

    // MARK: Models

    func testOpenAIRecommendsItsNewestChatModel() {
        let ids = ["gpt-4o", "gpt-5", "gpt-5.2-mini", "gpt-5.2-2025-12-11", "gpt-5.2", "gpt-realtime", "gpt-4o-audio-preview",
                   "o3", "text-embedding-3-large", "gpt-image-1", "gpt-4.1"]
        XCTAssertEqual(PlanCatalog.recommendedOpenAIModel(ids), "gpt-5.2")
        let offered = PlanCatalog.models(for: plan("openai"), listed: ids).map(\.id)
        XCTAssertEqual(offered.first, "gpt-5.2")
        XCTAssertFalse(offered.contains("gpt-realtime"))
        XCTAssertFalse(offered.contains("text-embedding-3-large"))
        XCTAssertFalse(offered.contains("o3"), "only gpt-* chat models")
    }

    func testAListedPlanPutsItsRecommendedModelFirstAndAnUnlistedOneKeepsItsOwn() {
        XCTAssertEqual(PlanCatalog.models(for: plan("moonshot-api"), listed: ["moonshot-v1", "kimi-k3", "kimi-k3.1-pro"]).map(\.id),
                       ["kimi-k3.1-pro", "kimi-k3", "moonshot-v1"])
        XCTAssertEqual(PlanCatalog.models(for: plan("kimi-code"), listed: ["whatever"]).map(\.id).first, "k3.1-pro",
                       "a plan whose /models isn't reliable offers its own list")
        XCTAssertEqual(PlanCatalog.models(for: plan("qwen-api"), listed: nil).map(\.id), ["qwen3.7-plus"])
    }

    // MARK: GLM thinking

    private func body(_ route: ProviderProfile, _ level: ThinkingLevel) throws -> [String: Any] {
        let data = try OpenAIClient(profile: route).makeBody(
            LLMRequest(systemPrompt: "", messages: [.user("hi")], tools: [], model: route.model, thinking: level))
        return try JSONSerialization.jsonObject(with: data) as! [String: Any]
    }

    func testGLMIsNeverToldNotToThinkAndGetsItsOwnWords() throws {
        let zai = ProviderProfile(kind: .openAICompat, name: "GLM Coding Plan", baseURL: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3")
        let expected: [ThinkingLevel: String] = [.off: "low", .low: "low", .medium: "high", .high: "high", .max: "max"]
        for (level, word) in expected {
            let b = try body(zai, level)
            XCTAssertEqual(b["reasoning_effort"] as? String, word, "\(level)")
            XCTAssertNil(b["chat_template_kwargs"], "a hosted API gets no template arguments")
            // Thinking on (it can't be off), and the earlier reasoning kept — Vision sends it back with each turn.
            let thinking = b["thinking"] as? [String: Any]
            XCTAssertEqual(thinking?["type"] as? String, "enabled", "\(level)")
            XCTAssertEqual(thinking?["clear_thinking"] as? Bool, false, "\(level)")
            XCTAssertNil(b["enable_thinking"])
        }
        // GLM-5.3 on your own server: still never thinking-off.
        let local = ProviderProfile(kind: .openAICompat, name: "Spark", baseURL: "http://spark.local:8002/v1", model: "glm-5.3-fp8")
        let b = try body(local, .off)
        XCTAssertEqual(b["reasoning_effort"] as? String, "low")
        XCTAssertNil(b["thinking"], "only Z.ai's own API gets Z.ai's thinking object")
        XCTAssertNil((b["chat_template_kwargs"] as? [String: Any])?["enable_thinking"])
        // Another model is unchanged.
        let qwen = ProviderProfile(kind: .openAICompat, name: "Spark", baseURL: "http://spark.local:8002/v1", model: "qwen3.8")
        XCTAssertEqual((try body(qwen, .off)["chat_template_kwargs"] as? [String: Any])?["enable_thinking"] as? Bool, false)
    }

    func testRoutesOnRetiredModelsMoveToTheirReplacements() {
        var k3 = ProviderProfile(kind: .openAICompat, name: "Kimi Code", baseURL: "https://api.kimi.ai/coding/v1/", model: "k3-256k")
        k3.contextWindow = 262_144
        let k2 = ProviderProfile(kind: .openAICompat, name: "Moonshot", baseURL: "https://api.moonshot.ai/v1", model: "kimi-k2.7-code")
        let coder = ProviderProfile(kind: .openAICompat, name: "Qwen", baseURL: "https://coding-intl.dashscope.aliyuncs.com/v1",
                                    model: "qwen3-coder-plus")
        let fine = ProviderProfile(kind: .openAICompat, name: "Kimi Code (China)", baseURL: "https://api.kimi.com/coding/v1", model: "k3.1-pro")
        // The same model id at an address that isn't a plan's is somebody's own server: left alone.
        let own = ProviderProfile(kind: .openAICompat, name: "Box", baseURL: "http://10.0.0.5:8000/v1", model: "k3")

        let result = PlanCatalog.movingOffRetiredModels([k3, k2, coder, fine, own])
        XCTAssertEqual(result.moves.map(\.from.model), ["k3-256k", "kimi-k2.7-code", "qwen3-coder-plus"])
        XCTAssertEqual(result.routes.map(\.model), ["k3.1-pro", "kimi-k3.1-pro", "qwen3.7-plus", "k3.1-pro", "k3"])
        XCTAssertNil(result.routes[0].contextWindow, "a window pinned to the old model goes back to Auto")
        XCTAssertEqual(result.moves[0].to.routeID, "Kimi Code|k3.1-pro", "the identity follows the model")
        XCTAssertTrue(PlanCatalog.movingOffRetiredModels([fine, own]).moves.isEmpty)
        // A route already on the replacement under the same name keeps its place; the retired one isn't merged in.
        let both = PlanCatalog.movingOffRetiredModels([ProviderProfile(kind: .openAICompat, name: "Kimi Code (China)",
                                                                       baseURL: "https://api.kimi.com/coding/v1", model: "k3"), fine])
        XCTAssertTrue(both.moves.isEmpty)
    }

    func testTheModelSubagentsUseMovesOffARetiredOneToo() {
        // It is stored apart from the route's own: left behind, every subagent request would fail.
        let base = "https://api.kimi.ai/coding/v1"
        let helper = ProviderProfile(kind: .openAICompat, name: "Kimi Code", baseURL: base, model: "k3.1-pro", subagentModel: "k3")
        let both = ProviderProfile(kind: .openAICompat, name: "Kimi 2", baseURL: base, model: "k3-256k", subagentModel: "k3")
        let own = ProviderProfile(kind: .openAICompat, name: "Box", baseURL: "http://10.0.0.5:8000/v1", model: "big", subagentModel: "k3")
        let result = PlanCatalog.movingOffRetiredModels([helper, both, own])
        XCTAssertEqual(result.routes.map(\.subagentModel), ["k3.1-pro", "k3.1-pro", "k3"])
        XCTAssertEqual(result.routes.map(\.model), ["k3.1-pro", "k3.1-pro", "big"])
        XCTAssertEqual(result.moves.map(\.from.name), ["Kimi 2"], "only a route's own model is part of its identity")
    }

    func testEveryReplacementIsAModelItsPlanServes() {
        for (planID, moves) in PlanCatalog.retiredModels {
            let plan = PlanCatalog.plan(planID)
            XCTAssertNotNil(plan, planID)
            let served = Set(plan?.models.map(\.id) ?? [])
            for (old, next) in moves {
                XCTAssertTrue(served.contains(next), "\(planID): \(next) (for \(old)) isn't in the plan's list")
                XCTAssertFalse(served.contains(old), "\(planID): \(old) is still offered")
            }
        }
    }
}
