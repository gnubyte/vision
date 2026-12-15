import Foundation

// MARK: - Subscription and API plans
//
// The plans the "Connect a subscription plan" guide knows: Z.ai's GLM Coding Plan and API, Kimi Code and the
// Moonshot API, OpenAI's API, Alibaba Cloud's Qwen Coding Plan and Model Studio API, and two hosts of open models
// billed per token — Fireworks AI and DigitalOcean's Gradient AI serverless inference — where each lives, where its
// key comes from, which models it offers, and what its terms ask of Vision. (Researched October 2026; Fireworks and
// DigitalOcean December 2026.)

/// One plan.
public struct SubscriptionPlan: Sendable, Equatable, Identifiable {
    /// A region the plan is sold in, with its own address and key page.
    public struct Region: Sendable, Equatable, Identifiable {
        public var id: String
        /// "International", "China"
        public var name: String
        public var baseURL: String
        public var keyPage: URL
        /// What to open on the key page when it isn't obvious ("Coding Plan", "API Keys").
        public var keyPlace: String?

        public init(id: String, name: String, baseURL: String, keyPage: URL, keyPlace: String? = nil) {
            self.id = id
            self.name = name
            self.baseURL = baseURL
            self.keyPage = keyPage
            self.keyPlace = keyPlace
        }
    }

    /// A model the plan offers.
    public struct Model: Sendable, Equatable, Identifiable {
        public var id: String
        /// "K2.8, up to 1M"
        public var note: String?
        public var contextWindow: Int?

        public init(_ id: String, note: String? = nil, contextWindow: Int? = nil) {
            self.id = id
            self.note = note
            self.contextWindow = contextWindow
        }
    }

    public var id: String
    /// "Z.ai", "Kimi", "OpenAI", "Alibaba Cloud"
    public var provider: String
    /// "Z.ai — GLM Coding Plan"
    public var name: String
    /// The route's name once saved ("GLM Coding Plan").
    public var routeName: String
    /// One line for the guide's card.
    public var summary: String
    public var regions: [Region]
    /// A monthly subscription (as opposed to paying per token).
    public var isSubscription: Bool
    /// Where to subscribe, when the plan says.
    public var subscribeURL: URL?
    /// What the key looks like.
    public var keyHint: String
    /// The plan's own models, recommended first (the fallback when `/models` doesn't list them).
    public var models: [Model]
    /// Whether `GET /models` is expected to answer with the plan's models.
    public var listsModels: Bool
    /// What the plan's terms ask, in a sentence.
    public var terms: String
    /// The terms allow only interactive use: the route is made `interactiveOnly`.
    public var interactiveOnly: Bool

    public var recommended: Model? { models.first }

    public func region(_ id: String?) -> Region {
        regions.first { $0.id == id } ?? regions[0]
    }

    /// The numbered steps to get a key, for the guide.
    public func keySteps(region: Region) -> [String] {
        let site = region.keyPage.host ?? region.keyPage.absoluteString
        var steps = ["Sign in at **\(site)** (or create an account)."]
        if isSubscription {
            let where_ = subscribeURL.map { " at **\($0.host ?? $0.absoluteString)\($0.path)**" } ?? ""
            steps.append("Subscribe to the plan\(where_) if you haven't yet.")
        } else {
            steps.append("Add a payment method or credit if the account has none.")
        }
        steps.append("Open the key page" + (region.keyPlace.map { " — **\($0)**" } ?? "") + ".")
        steps.append("Create a key and copy it. It's shown only once.")
        return steps
    }
}

public enum PlanCatalog {
    private static func url(_ text: String) -> URL { URL(string: text)! }

    public static let plans: [SubscriptionPlan] = [
        SubscriptionPlan(
            id: "zai-coding", provider: "Z.ai", name: "Z.ai — GLM Coding Plan", routeName: "GLM Coding Plan",
            summary: "A monthly plan for GLM-5.3 in coding tools.",
            regions: [
                .init(id: "international", name: "International", baseURL: "https://api.z.ai/api/coding/paas/v4",
                      keyPage: url("https://z.ai/manage-apikey/apikey-list"), keyPlace: "API Keys"),
                .init(id: "china", name: "China (BigModel)", baseURL: "https://open.bigmodel.cn/api/coding/paas/v4",
                      keyPage: url("https://open.bigmodel.cn/usercenter/apikeys"), keyPlace: "API Keys"),
            ],
            isSubscription: true, subscribeURL: url("https://z.ai/subscribe"),
            keyHint: "A long string of letters and digits, usually with a dot in the middle. Coding Plan keys work only on the coding address.",
            models: [.init("glm-5.3", note: "1M context", contextWindow: 1_000_000)],
            listsModels: false,
            terms: "Z.ai offers the Coding Plan for use in coding tools.",
            interactiveOnly: false),
        SubscriptionPlan(
            id: "zai-api", provider: "Z.ai", name: "Z.ai — pay-as-you-go API", routeName: "Z.ai API",
            summary: "GLM-5.3, billed per token.",
            regions: [
                .init(id: "international", name: "International", baseURL: "https://api.z.ai/api/paas/v4",
                      keyPage: url("https://z.ai/manage-apikey/apikey-list"), keyPlace: "API Keys"),
                .init(id: "china", name: "China (BigModel)", baseURL: "https://open.bigmodel.cn/api/paas/v4",
                      keyPage: url("https://open.bigmodel.cn/usercenter/apikeys"), keyPlace: "API Keys"),
            ],
            isSubscription: false, subscribeURL: nil,
            keyHint: "An API key (not a Coding Plan key): a long string of letters and digits, usually with a dot in the middle.",
            models: [.init("glm-5.3", note: "1M context", contextWindow: 1_000_000)],
            listsModels: false,
            terms: "Billed per token.",
            interactiveOnly: false),
        SubscriptionPlan(
            id: "kimi-code", provider: "Kimi", name: "Kimi Code (subscription)", routeName: "Kimi Code",
            summary: "Kimi's coding subscription: K2.8 with up to 1M context, and K3.",
            regions: [
                .init(id: "international", name: "International", baseURL: "https://api.kimi.ai/coding/v1",
                      keyPage: url("https://www.kimi.com/code/console"), keyPlace: "API Keys (up to 5)"),
                .init(id: "china", name: "China", baseURL: "https://api.kimi.com/coding/v1",
                      keyPage: url("https://www.kimi.com/code/console"), keyPlace: "API Keys (up to 5)"),
            ],
            isSubscription: true, subscribeURL: nil,
            keyHint: "Starts with sk-.",
            models: [.init("kimi-for-coding", note: "K2.8, up to 1M", contextWindow: 1_000_000), .init("k3"),
                     .init("k3-256k", contextWindow: 262_144), .init("kimi-for-coding-highspeed")],
            listsModels: false,
            terms: "Kimi Code is for coding apps that call it as themselves: Vision tells Kimi it is Vision, and never imitates another tool.",
            interactiveOnly: false),
        SubscriptionPlan(
            id: "moonshot-api", provider: "Moonshot", name: "Moonshot (Kimi) — pay-as-you-go API", routeName: "Moonshot",
            summary: "Kimi models on Moonshot's own platform, paid from prepaid credit.",
            regions: [
                .init(id: "international", name: "International", baseURL: "https://api.moonshot.ai/v1",
                      keyPage: url("https://platform.moonshot.ai/console/api-keys")),
                .init(id: "china", name: "China", baseURL: "https://api.moonshot.cn/v1",
                      keyPage: url("https://platform.moonshot.cn/console/api-keys")),
            ],
            isSubscription: false, subscribeURL: nil,
            keyHint: "Starts with sk-. A key works only in the region it was made in.",
            models: [.init("kimi-k2.7-code")],
            listsModels: true,
            terms: "Prepaid credit; keys are region-specific.",
            interactiveOnly: false),
        SubscriptionPlan(
            id: "openai", provider: "OpenAI", name: "OpenAI API", routeName: "OpenAI",
            summary: "GPT models through OpenAI's API, billed per token.",
            regions: [
                .init(id: "international", name: "International", baseURL: "https://api.openai.com/v1",
                      keyPage: url("https://platform.openai.com/api-keys")),
            ],
            isSubscription: false, subscribeURL: nil,
            keyHint: "Starts with sk- (often sk-proj-).",
            models: [],
            listsModels: true,
            terms: "A ChatGPT Plus or Pro subscription doesn't include API access — the API is billed separately at platform.openai.com.",
            interactiveOnly: false),
        SubscriptionPlan(
            id: "qwen-coding", provider: "Alibaba Cloud", name: "Qwen — Alibaba Cloud Coding Plan", routeName: "Qwen Coding Plan",
            summary: "A monthly plan for Qwen3.7, Qwen3 Coder and more, for working in coding tools yourself.",
            regions: [
                .init(id: "international", name: "International", baseURL: "https://coding-intl.dashscope.aliyuncs.com/v1",
                      keyPage: url("https://modelstudio.console.alibabacloud.com/"), keyPlace: "Coding Plan"),
                .init(id: "china", name: "China", baseURL: "https://coding.dashscope.aliyuncs.com/v1",
                      keyPage: url("https://bailian.console.aliyun.com/cn-beijing/subscription/coding-plan"), keyPlace: "Coding Plan"),
            ],
            isSubscription: true, subscribeURL: nil,
            keyHint: "Starts with sk-sp-. (A plain sk- key is a pay-as-you-go key.)",
            models: [.init("qwen3.7-plus"), .init("qwen3.6-plus"), .init("qwen3-coder-plus"), .init("qwen3-coder-next"),
                     .init("qwen3.5-plus"), .init("kimi-k2.5"), .init("glm-5"), .init("MiniMax-M2.5")],
            listsModels: false,
            terms: "Alibaba allows the Coding Plan only for interactive use in coding tools — not for automated scripts or unattended work. Vision won't run the task queue on it.",
            interactiveOnly: true),
        SubscriptionPlan(
            id: "qwen-api", provider: "Alibaba Cloud", name: "Qwen — Model Studio pay-as-you-go", routeName: "Qwen (Model Studio)",
            summary: "Qwen models through Alibaba Cloud Model Studio, billed per token.",
            regions: [
                .init(id: "international", name: "International", baseURL: "https://dashscope-intl.aliyuncs.com/compatible-mode/v1",
                      keyPage: url("https://modelstudio.console.alibabacloud.com/"), keyPlace: "API Keys"),
                .init(id: "china", name: "China", baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
                      keyPage: url("https://bailian.console.aliyun.com/"), keyPlace: "API-KEY"),
            ],
            isSubscription: false, subscribeURL: nil,
            keyHint: "Starts with sk-.",
            models: [.init("qwen3.7-plus")],
            listsModels: true,
            terms: "Billed per token.",
            interactiveOnly: false),
        SubscriptionPlan(
            id: "fireworks", provider: "Fireworks AI", name: "Fireworks AI — pay-as-you-go API", routeName: "Fireworks AI",
            summary: "Open models — GLM, Kimi, MiniMax, Qwen, gpt-oss — on Fireworks' fast serverless inference, billed per token.",
            regions: [
                .init(id: "international", name: "International", baseURL: "https://api.fireworks.ai/inference/v1",
                      keyPage: url("https://app.fireworks.ai/settings/users/api-keys"), keyPlace: "API Keys"),
            ],
            isSubscription: false, subscribeURL: nil,
            keyHint: "Usually starts with fw_.",
            models: [.init("accounts/fireworks/models/glm-5p3", note: "GLM-5.3, 1M context", contextWindow: 1_048_576),
                     .init("accounts/fireworks/models/kimi-k3", note: "Kimi K3, 1M context", contextWindow: 1_048_576),
                     .init("accounts/fireworks/models/minimax-m3", note: "MiniMax M3", contextWindow: 512_000),
                     .init("accounts/fireworks/models/qwen4-max", note: "Qwen4 Max", contextWindow: 262_144),
                     .init("accounts/fireworks/models/gpt-oss-120b", note: "gpt-oss-120b", contextWindow: 131_072)],
            listsModels: true,
            terms: "Billed per token. Fireworks retires serverless models from time to time, so Vision offers what /models lists today.",
            interactiveOnly: false),
        SubscriptionPlan(
            id: "digitalocean", provider: "DigitalOcean", name: "DigitalOcean — Gradient AI serverless inference", routeName: "DigitalOcean",
            summary: "Open models and hosted OpenAI and Anthropic models through one DigitalOcean endpoint, billed per token.",
            regions: [
                .init(id: "international", name: "International", baseURL: "https://inference.do-ai.run/v1",
                      keyPage: url("https://cloud.digitalocean.com/model-studio/manage-keys"), keyPlace: "Model Access Keys"),
            ],
            isSubscription: false, subscribeURL: nil,
            keyHint: "A model access key (usually starts with sk-do-), made under Serverless Inference ▸ Model Access Keys.",
            models: [.init("glm-5.3", note: "1M context", contextWindow: 1_000_000),
                     .init("kimi-k3", note: "1M context", contextWindow: 1_048_576),
                     .init("deepseek-v4.1-flash", note: "1M context", contextWindow: 1_048_576),
                     .init("qwen3.8-max", note: "1M context", contextWindow: 1_000_000),
                     .init("openai-gpt-oss-120b", note: "128K context", contextWindow: 128_000)],
            listsModels: true,
            terms: "Billed per token to your DigitalOcean account. A model access key can be limited to some models — /models lists the ones it may use.",
            interactiveOnly: false),
    ]

    public static func plan(_ id: String) -> SubscriptionPlan? { plans.first { $0.id == id } }

    /// The plan a route was made from, recognised by its address (nil for anything else).
    public static func plan(for route: ProviderProfile) -> SubscriptionPlan? {
        let base = route.baseURL.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return plans.first { plan in
            plan.regions.contains { base == $0.baseURL.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        }
    }

    // MARK: The key

    /// A hint for a pasted key that is recognisably the wrong one (nil when nothing stands out).
    public static func keyProblem(_ raw: String, plan: SubscriptionPlan) -> String? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        if key.contains(where: \.isWhitespace) { return "The key has spaces or line breaks in it. Copy it again, in one piece." }
        if key.hasPrefix("Bearer ") || key.lowercased().hasPrefix("bearer ") { return "Paste the key alone, without “Bearer”." }
        switch plan.id {
        case "qwen-coding":
            if key.hasPrefix("sk-") && !key.hasPrefix("sk-sp-") {
                return "That looks like a pay-as-you-go Model Studio key (sk-…). A Coding Plan key starts with sk-sp- — it's on the Coding Plan page. Or choose “Qwen — Model Studio pay-as-you-go” for this key."
            }
        case "qwen-api":
            if key.hasPrefix("sk-sp-") {
                return "That's a Coding Plan key (sk-sp-…). Choose “Qwen — Alibaba Cloud Coding Plan” for it."
            }
        case "openai":
            if !key.hasPrefix("sk-") { return "OpenAI keys start with sk-. Copy the key from platform.openai.com/api-keys." }
        case "kimi-code", "moonshot-api":
            if !key.hasPrefix("sk-") { return "Kimi and Moonshot keys start with sk-." }
        case "zai-coding", "zai-api":
            if key.hasPrefix("sk-") { return "That looks like another service's key. Z.ai keys come from z.ai (or open.bigmodel.cn) and don't start with sk-." }
        default:
            break
        }
        return nil
    }

    // MARK: Checking it

    /// What a failed check means, in plain words.
    public static func explain(_ error: Error, plan: SubscriptionPlan, region: SubscriptionPlan.Region) -> String {
        if let llm = error as? LLMError {
            switch llm {
            case .http(let status, let body), .rejected(let status, _, let body, _):
                return explain(status: status, body: body, plan: plan, region: region)
            case .connection, .sse:
                return "Couldn't reach \(region.baseURL). Check your internet connection, then try again."
            default:
                break
            }
        }
        if error is URLError {
            return "Couldn't reach \(region.baseURL). Check your internet connection, then try again."
        }
        return error.localizedDescription
    }

    static func explain(status: Int, body: String, plan: SubscriptionPlan, region: SubscriptionPlan.Region) -> String {
        let regionName = region.name.components(separatedBy: " (").first ?? region.name
        switch status {
        case 401:
            var text = plan.regions.count > 1
                ? "The key wasn't accepted — check it's a \(plan.name) key for the \(regionName) region."
                : "The key wasn't accepted — check it's a \(plan.name) key."
            if plan.id == "zai-coding" { text += " (A Coding Plan key works only on the coding address.)" }
            return text
        case 403:
            if plan.id == "kimi-code" { return kimiRestriction }
            return "\(plan.name) refused the request (403): \(snippet(body)). The plan may not include this model, or this kind of app."
        case 429:
            return "The plan's usage limit is used up for now. Try again later, or check the plan's usage page."
        case 404:
            return "\(region.baseURL) doesn't know that request (404). Check the region, and that the model is in the plan."
        default:
            return "\(plan.name) replied \(status): \(snippet(body))"
        }
    }

    /// Kimi Code turning Vision away because it is not one of the coding agents the plan names.
    public static let kimiRestriction =
        "Kimi Code answered that it is only for certain coding agents. Vision tells Kimi honestly that it is Vision and won't pretend to be another app. Use the Moonshot platform API instead — “Moonshot (Kimi) — pay-as-you-go API” in this guide — which works with any app."

    /// A chat error from a route that is a Kimi Code plan, explained (nil when it's something else).
    public static func explainChatError(_ error: Error, route: ProviderProfile?) -> String? {
        guard let route, plan(for: route)?.id == "kimi-code", let llm = error as? LLMError else { return nil }
        switch llm {
        case .http(403, _), .rejected(403, _, _, _): return kimiRestriction
        default: return nil
        }
    }

    private static func snippet(_ body: String) -> String {
        if let data = body.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = obj["error"] as? [String: Any], let message = error["message"] as? String { return String(message.prefix(200)) }
            if let message = obj["message"] as? String { return String(message.prefix(200)) }
            if let error = obj["error"] as? String { return String(error.prefix(200)) }
        }
        let flat = body.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return flat.isEmpty ? "no details" : String(flat.prefix(200))
    }

    // MARK: Models

    /// The models to offer once the key works: what `/models` listed (for a plan that lists them), else the plan's
    /// own; the recommended one first.
    public static func models(for plan: SubscriptionPlan, listed: [String]?) -> [SubscriptionPlan.Model] {
        guard let listed, !listed.isEmpty, plan.listsModels else { return plan.models }
        var ids = listed
        if plan.id == "openai" {
            ids = listed.filter(isOpenAIChatModel)
            if let best = recommendedOpenAIModel(listed) { ids = [best] + ids.filter { $0 != best } }
        } else {
            if plan.id == "fireworks" || plan.id == "digitalocean" {
                ids = listed.filter(isChatModel)
                // Nothing that looks like a chat model (a key limited to embeddings, say): offer the plan's own.
                if ids.isEmpty { return plan.models }
            }
            // The plan's own models that are served, in its order, then everything else as listed.
            let known = plan.models.map(\.id).filter(ids.contains)
            ids = known + ids.filter { !known.contains($0) }
        }
        return ids.map { id in plan.models.first { $0.id == id } ?? SubscriptionPlan.Model(id) }
    }

    /// Whether a model a host of many models lists (Fireworks, DigitalOcean) chats, as far as its id tells — not an
    /// embedding, reranking, speech or image model.
    static func isChatModel(_ id: String) -> Bool {
        let lower = id.lowercased()
        let excluded = ["embed", "rerank", "whisper", "transcri", "tts", "flux", "stable-diffusion", "sdxl",
                        "playground-v", "image-gen", "moderation"]
        return !excluded.contains { lower.contains($0) }
    }

    /// The newest `gpt-*` chat model OpenAI's list has ("gpt-5.2" over "gpt-5" over "gpt-4.1"; a full model over
    /// its mini or nano; the plain alias over a dated snapshot).
    public static func recommendedOpenAIModel(_ ids: [String]) -> String? {
        let chat = ids.filter(isOpenAIChatModel)
        func rank(_ id: String) -> (Double, Int, Int, Int) {
            let rest = id.dropFirst(4)   // after "gpt-"
            let number = rest.prefix { $0.isNumber || $0 == "." }
            let version = Double(number) ?? 0
            let lower = id.lowercased()
            let size = lower.contains("nano") ? 0 : lower.contains("mini") ? 1 : 2
            let dated = id.range(of: #"-\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil ? 0 : 1
            return (version, size, dated, -id.count)
        }
        return chat.max { rank($0) < rank($1) }
    }

    /// A `gpt-*` model that chats (not audio, realtime, speech, images or search).
    static func isOpenAIChatModel(_ id: String) -> Bool {
        let lower = id.lowercased()
        guard lower.hasPrefix("gpt-"), lower.dropFirst(4).first?.isNumber == true else { return false }
        let excluded = ["audio", "realtime", "transcribe", "tts", "image", "search", "instruct", "embedding", "moderation"]
        return !excluded.contains { lower.contains($0) }
    }
}

// MARK: - GLM's thinking

/// GLM-5.3 always thinks: a request that turns thinking off (`enable_thinking: false`, `thinking.type: disabled`)
/// fails, and its `reasoning_effort` words are `low`, `high` and `max`.
public enum GLMThinking {
    /// Whether a route's model follows these rules: anything on Z.ai / BigModel, and any GLM-5 model wherever it
    /// runs (the Qwen Coding Plan serves `glm-5`) — the same scope as Vision for Windows.
    public static func applies(to profile: ProviderProfile, model: String) -> Bool {
        if model.lowercased().hasPrefix("glm-5") { return true }
        guard let host = URL(string: profile.baseURL)?.host?.lowercased() else { return false }
        return ["z.ai", "bigmodel.cn"].contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Off → low, Low → low, Medium → high, High → high, Max → max.
    public static func effort(_ level: ThinkingLevel) -> String {
        switch level {
        case .off, .low: "low"
        case .medium, .high: "high"
        case .max: "max"
        }
    }
}
