import Foundation
import Observation
import VisionHarnessCore

// MARK: - Wanda's private, ready local setup
//
// This type deliberately recommends only routes already present in AppConfig. Discovery is a read-only GET of each
// configured private endpoint, never a port scan or an implicit provider/key creation. Applying a model is a Wanda-only
// callback: this service never changes AppConfig.activeRoute, the ordinary chat fleet, or a Swapper's serving model.

/// What one configured model endpoint is serving right now. `tools` is an optional live/backend assertion; when it is
/// nil the recommendation policy uses a conservative model-family hint and labels it "likely", not "verified".
struct WandaLocalRouteStatus: Equatable, Sendable {
    var isReady: Bool
    var actualModel: String?
    var modelTitle: String?
    var servedModels: [String]
    var tools: Bool?
    var vision: Bool?
    var contextWindow: Int?
    var decodeTokensPerSecond: Double?
    var speedIsMeasured: Bool
    var isSwitching: Bool
    var serverName: String?
    var detail: String?

    init(isReady: Bool, actualModel: String? = nil, modelTitle: String? = nil, servedModels: [String] = [],
         tools: Bool? = nil, vision: Bool? = nil, contextWindow: Int? = nil,
         decodeTokensPerSecond: Double? = nil, speedIsMeasured: Bool = false,
         isSwitching: Bool = false, serverName: String? = nil, detail: String? = nil) {
        self.isReady = isReady
        self.actualModel = actualModel
        self.modelTitle = modelTitle
        self.servedModels = servedModels
        self.tools = tools
        self.vision = vision
        self.contextWindow = contextWindow
        self.decodeTokensPerSecond = decodeTokensPerSecond
        self.speedIsMeasured = speedIsMeasured
        self.isSwitching = isSwitching
        self.serverName = serverName
        self.detail = detail
    }

    static func ready(actualModel: String, servedModels: [String]? = nil, tools: Bool? = nil,
                      vision: Bool? = nil, contextWindow: Int? = nil, decodeTokensPerSecond: Double? = nil,
                      speedIsMeasured: Bool = false, modelTitle: String? = nil, serverName: String? = nil) -> Self {
        Self(isReady: true, actualModel: actualModel, modelTitle: modelTitle,
             servedModels: servedModels ?? [actualModel], tools: tools, vision: vision,
             contextWindow: contextWindow, decodeTokensPerSecond: decodeTokensPerSecond,
             speedIsMeasured: speedIsMeasured, serverName: serverName)
    }

    static func unavailable(_ detail: String, isSwitching: Bool = false) -> Self {
        Self(isReady: false, isSwitching: isSwitching, detail: detail)
    }
}

struct WandaLocalRouteCandidate: Equatable, Sendable {
    /// The existing stored profile. Its model may be stale after a Swapper switch; `status.actualModel` is authoritative.
    var route: ProviderProfile
    var status: WandaLocalRouteStatus

    init(route: ProviderProfile, status: WandaLocalRouteStatus) {
        self.route = route
        self.status = status
    }

    var tools: WandaModelCapability { WandaLocalRecommendationPolicy.toolCapability(of: self) }
    var vision: WandaModelCapability { WandaLocalRecommendationPolicy.visionCapability(of: self) }
}

enum WandaModelCapability: String, Equatable, Sendable {
    case supported
    case unsupported
    case unknown

    var toolLabel: String {
        switch self {
        case .supported: "Tools likely"
        case .unsupported: "No tool calling"
        case .unknown: "Tools unverified"
        }
    }

    var visionLabel: String {
        switch self {
        case .supported: "Vision"
        case .unsupported: "Text only"
        case .unknown: "Vision unverified"
        }
    }
}

/// A concrete, usable recommendation: both the existing route's identity/nickname and the id its server reports now.
struct WandaModelRecommendation: Equatable, Sendable {
    let route: ProviderProfile
    let actualModel: String
    let modelTitle: String?
    let serverName: String?
    let tools: WandaModelCapability
    let vision: WandaModelCapability
    let contextWindow: Int?
    let decodeTokensPerSecond: Double?
    let speedIsMeasured: Bool

    var routeID: String { route.routeID }
    var nickname: String { route.displayName }
    var configuredModel: String { route.model }
    var isPrivate: Bool { route.isPrivateRoute && RoutePrivacy.isPrivateAddress(route.baseURL) }
    var privacyLabel: String { "Private local/LAN" }

    /// A copy suitable for a Wanda-owned client. The configured route id remains available separately for a keyed,
    /// pinned transport probe; this copy intentionally carries no API key read by the setup service.
    var resolvedRoute: ProviderProfile {
        var resolved = route
        resolved.model = actualModel
        resolved.apiKey = nil
        return resolved
    }

    var speedLabel: String? {
        guard let decodeTokensPerSecond, decodeTokensPerSecond > 0 else { return nil }
        let value = Int(decodeTokensPerSecond.rounded())
        return speedIsMeasured ? "\(value) tok/s measured" : "~\(value) tok/s"
    }

    var summary: String { "\(nickname) · \(actualModel)" }
    var capabilityLabel: String { "\(tools.toolLabel) · \(vision.visionLabel)" }
    var detailLabel: String {
        var parts = [privacyLabel, capabilityLabel]
        if let contextWindow, contextWindow > 0 {
            parts.append("\(SwapperStatus.shortWindow(contextWindow)) context")
        }
        if let speedLabel { parts.append(speedLabel) }
        if let serverName, !serverName.isEmpty { parts.append(serverName) }
        return parts.joined(separator: " · ")
    }
}

/// Pure ranking. Only enabled, answering, private local/LAN, tool-capable-or-unverified routes are eligible. Qwen4
/// 35B-A3B is deliberately the strongest preference; other Qwen routes (including an Atomic Chat local Qwen route)
/// outrank generic/unknown models. Known text-only and smaller models rank lower but remain honest fallbacks.
enum WandaLocalRecommendationPolicy {
    static func recommendation(from candidates: [WandaLocalRouteCandidate]) -> WandaModelRecommendation? {
        candidates.compactMap { candidate -> (recommendation: WandaModelRecommendation, score: Int)? in
            guard let recommendation = recommendation(for: candidate) else { return nil }
            return (recommendation, score(of: candidate))
        }.sorted { left, right in
            if left.score != right.score { return left.score > right.score }
            return left.recommendation.routeID.localizedStandardCompare(right.recommendation.routeID) == .orderedAscending
        }.first?.recommendation
    }

    static func recommendation(for candidate: WandaLocalRouteCandidate) -> WandaModelRecommendation? {
        let route = candidate.route
        let status = candidate.status
        guard route.isEnabled, route.kind != .bedrock,
              route.isPrivateRoute, RoutePrivacy.isPrivateAddress(route.baseURL),
              !route.isGuardianChatOnly, status.isReady, !status.isSwitching,
              let model = status.actualModel?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty,
              candidate.tools != .unsupported else { return nil }
        var stored = route
        stored.apiKey = nil
        return WandaModelRecommendation(route: stored, actualModel: model, modelTitle: status.modelTitle,
                                        serverName: status.serverName, tools: candidate.tools, vision: candidate.vision,
                                        contextWindow: status.contextWindow,
                                        decodeTokensPerSecond: status.decodeTokensPerSecond,
                                        speedIsMeasured: status.speedIsMeasured)
    }

    static func toolCapability(of candidate: WandaLocalRouteCandidate) -> WandaModelCapability {
        if candidate.route.isGuardianChatOnly || candidate.status.tools == false { return .unsupported }
        if candidate.status.tools == true { return .supported }
        let text = modelText(candidate)
        let nonChat = ["whisper", "embedding", "embed", "rerank", "moderation", "tinyasr", "kittentts",
                       "text-to-speech", "stable-diffusion", "qwen-image", "tts-"]
        if nonChat.contains(where: { text.contains($0) }) { return .unsupported }
        let knownFamilies = ["qwen", "deepseek", "gpt-4", "gpt-5", "gpt-oss", "llama-3", "llama3",
                             "mistral", "command-r", "glm-"]
        return knownFamilies.contains(where: { text.contains($0) }) ? .supported : .unknown
    }

    static func visionCapability(of candidate: WandaLocalRouteCandidate) -> WandaModelCapability {
        if candidate.route.imagesPerRequest == 0 || candidate.status.vision == false || candidate.route.vision == false {
            return .unsupported
        }
        if candidate.status.vision == true || candidate.route.vision == true { return .supported }
        let text = modelText(candidate)
        let hints = ["qwen-vl", "qwen2-vl", "qwen2.5-vl", "qwen3-vl", "qwen4-vl", "-vl-", "llava",
                     "pixtral", "multimodal", "vision"]
        return hints.contains(where: { text.contains($0) }) ? .supported : .unknown
    }

    private static func modelText(_ candidate: WandaLocalRouteCandidate) -> String {
        [candidate.status.actualModel, candidate.status.modelTitle, candidate.route.model]
            .compactMap { $0?.lowercased() }.joined(separator: " ")
    }

    private static func score(of candidate: WandaLocalRouteCandidate) -> Int {
        let text = modelText(candidate)
        let compact = text.filter { $0.isLetter || $0.isNumber }
        var score = 0
        let qwen4 = compact.contains("qwen4")
        if qwen4 && compact.contains("35b") && compact.contains("a3b") { score += 100_000 }
        if compact.contains("qwen") { score += 20_000 }

        switch candidate.tools {
        case .supported: score += 8_000
        case .unknown: score += 1_000
        case .unsupported: break
        }
        switch candidate.vision {
        case .supported: score += 3_000
        case .unknown: score += 1_000
        case .unsupported: break
        }
        if let billions = parameterBillions(text) { score += Int(min(billions, 100) * 40) }
        if let context = candidate.status.contextWindow, context > 0 { score += min(context / 1024, 512) }
        if let speed = candidate.status.decodeTokensPerSecond, speed.isFinite, speed > 0 {
            score += Int(min(speed, 200) * 2)
        }
        if candidate.status.serverName != nil { score += 250 }
        // For the same model family, a server on this Mac avoids LAN/TLS latency and leaves the Spark free for other
        // work. This makes Atomic Chat's local Qwen4 win without hardcoding a provider nickname.
        if let host = URL(string: candidate.route.baseURL)?.host?.lowercased(),
           ["127.0.0.1", "localhost", "::1"].contains(host) { score += 1_200 }
        return score
    }

    private static func parameterBillions(_ text: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: #"(?i)(?<![0-9.])([0-9]+(?:\.[0-9]+)?)b(?![a-z])"#) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let range = Range(match.range(at: 1), in: text) else { return nil }
            return Double(text[range])
        }.max()
    }
}

// MARK: - Async seams

protocol WandaLocalRouteProbing: Sendable {
    func probe(_ route: ProviderProfile) async -> WandaLocalRouteStatus
}

/// Production readiness is a real `/models` response. A configured id missing from a multi-model server is stale, not
/// ready. A one-model server may resolve a stale/alias id to the one model it actually serves (the Swapper behavior).
struct WandaLiveRouteProbe: WandaLocalRouteProbing {
    init() {}

    func probe(_ route: ProviderProfile) async -> WandaLocalRouteStatus {
        let client = ProviderClients.make(route)
        do {
            let served = try await client.listModels().filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard !served.isEmpty else { return .unavailable("The model server answered but listed no models.") }
            guard let actual = Self.actualModel(configured: route.model, served: served) else {
                return .unavailable("The configured model is not in this server's current model list.")
            }
            return .ready(actualModel: actual, servedModels: served)
        } catch {
            let message = (error as? LLMError)?.errorDescription ?? error.localizedDescription
            return .unavailable(message)
        }
    }

    static func actualModel(configured: String, served: [String]) -> String? {
        let wanted = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = served.first(where: { $0 == wanted }) { return exact }
        if let insensitive = served.first(where: { $0.caseInsensitiveCompare(wanted) == .orderedSame }) { return insensitive }
        let base = wanted.split(separator: "/").last.map(String.init) ?? wanted
        if let baseMatch = served.first(where: {
            let entryBase = $0.split(separator: "/").last.map(String.init) ?? $0
            return entryBase.caseInsensitiveCompare(base) == .orderedSame
        }) { return baseMatch }
        return served.count == 1 ? served[0] : nil
    }
}

@MainActor
protocol WandaLocalVoiceControlling: AnyObject {
    var isInstalling: Bool { get }
    func state(for engine: LocalVoiceEngine) -> LocalVoiceUIState
    func refresh(_ engine: LocalVoiceEngine, language: String) async
    func setup(_ engine: LocalVoiceEngine, language: String)
}

extension LocalVoiceManager: WandaLocalVoiceControlling {}

// MARK: - Parent-facing service

/// A route probe is advisory and must never hold Wanda hostage to a dead or stale server. URLSession cancellation is not
/// required to be immediate, so completion is one-shot and the losing task is simply left without any side effects.
private final class WandaRouteProbeCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func resume(_ status: WandaLocalRouteStatus, continuation: CheckedContinuation<WandaLocalRouteStatus, Never>) {
        let shouldResume = lock.withLock {
            if resumed { return false }
            resumed = true
            return true
        }
        if shouldResume { continuation.resume(returning: status) }
    }
}

@MainActor
@Observable
final class WandaLocalSetup {
    static let automaticDictationKey = "Vision.wanda.automatic.dictation.engine"
    static let automaticSpeechKey = "Vision.wanda.automatic.speech.engine"
    static let automaticPocketVoiceKey = "Vision.wanda.automatic.pocket.voice"

    @ObservationIgnored private let config: AppConfig
    @ObservationIgnored private let spark: SparkController?
    @ObservationIgnored private let voices: any WandaLocalVoiceControlling
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let routeProbe: any WandaLocalRouteProbing
    /// WandaController owns what this means. It should retain the route for Wanda only, not call `config.activate` or
    /// `makeMain`. The recommendation also returns directly from `applyRecommendedModel` for parents that need no closure.
    @ObservationIgnored private let onApplyModel: (@MainActor (WandaModelRecommendation) -> Void)?

    private(set) var candidates: [WandaLocalRouteCandidate] = []
    private(set) var currentRecommendation: WandaModelRecommendation?
    private(set) var appliedRecommendation: WandaModelRecommendation?
    private(set) var configuredLocalRouteCount = 0
    private(set) var isRefreshing = false
    private(set) var isPreparingVoices = false
    private(set) var lastRefresh: Date?
    private(set) var voiceMessage: String?

    init(config: AppConfig, spark: SparkController? = nil,
         voices: any WandaLocalVoiceControlling = LocalVoiceManager.shared,
         defaults: UserDefaults = .standard, routeProbe: (any WandaLocalRouteProbing)? = nil,
         onApplyModel: (@MainActor (WandaModelRecommendation) -> Void)? = nil) {
        self.config = config
        self.spark = spark
        self.voices = voices
        self.defaults = defaults
        self.routeProbe = routeProbe ?? WandaLiveRouteProbe()
        self.onApplyModel = onApplyModel
        // Deliberately no probe, voice refresh, install, preference write, or model application here.
    }

    func recommendation() -> WandaModelRecommendation? { currentRecommendation }

    private func probeWithDeadline(_ route: ProviderProfile, seconds: UInt64 = 5) async -> WandaLocalRouteStatus {
        await withCheckedContinuation { continuation in
            let completion = WandaRouteProbeCompletion()
            let probe = routeProbe
            Task {
                let status = await probe.probe(route)
                completion.resume(status, continuation: continuation)
            }
            Task {
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                completion.resume(.unavailable("\(route.name) did not answer within \(seconds) seconds."),
                                  continuation: continuation)
            }
        }
    }

    /// Read configured local/LAN routes and local voice status. Already-installed Kitten/tinyASR are selected when the
    /// user hasn't explicitly chosen another engine. This method never installs anything and never switches a model server.
    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        // SparkController performs GET status checks only. No swap/install/context/picture action is exposed here.
        await spark?.refreshAllIfStale()

        let allLocal = config.providers.filter {
            $0.isEnabled && $0.isPrivateRoute && RoutePrivacy.isPrivateAddress($0.baseURL)
        }
        configuredLocalRouteCount = allLocal.count
        let probes = allLocal.filter { !$0.isGuardianChatOnly && $0.kind != .bedrock }.map { stored -> (ProviderProfile, ProviderProfile, Bool) in
            var keyed = stored
            let key = config.apiKey(for: stored)
            keyed.apiKey = key.isEmpty ? nil : key
            return (stored, keyed, config.learnedImageLimits[stored.routeID] == 0)
        }
        var found: [WandaLocalRouteCandidate] = []
        await withTaskGroup(of: WandaLocalRouteCandidate.self) { group in
            for (stored, keyed, learnedNoVision) in probes {
                group.addTask {
                    var status = await self.probeWithDeadline(keyed)
                    if learnedNoVision { status.vision = false }
                    return WandaLocalRouteCandidate(route: stored, status: status)
                }
            }
            for await candidate in group { found.append(candidate) }
        }
        guard !Task.isCancelled else { return }
        candidates = found.map { candidate in
            var candidate = candidate
            candidate.status = overlaySpark(candidate.status, route: candidate.route)
            return candidate
        }.sorted { $0.route.routeID < $1.route.routeID }
        currentRecommendation = WandaLocalRecommendationPolicy.recommendation(from: candidates)
        lastRefresh = Date()

        await refreshVoiceStatus()
        selectReadyVoicesWithoutSetup()
    }

    /// Apply the current best route to Wanda only. On first use this performs readiness discovery. No global/chat route
    /// or provider list is changed. Nil means there is no answering private local/LAN route to recommend.
    @discardableResult
    func applyRecommendedModel() async -> WandaModelRecommendation? {
        if lastRefresh == nil { await refresh() }
        guard let recommendation = currentRecommendation else { return nil }
        appliedRecommendation = recommendation
        onApplyModel?(recommendation)
        return recommendation
    }

    /// Explicit parent action: refresh, install missing *ungated* Kitten/tinyASR engines, then select whichever are ready.
    /// Explicit non-target voice choices are left alone and are not used as a reason to install an unwanted engine.
    /// NeuTTS is never installed here because its initial model download is gated.
    @discardableResult
    func prepareRecommendedVoices() async -> Bool {
        guard !isPreparingVoices else { return false }
        guard !voices.isInstalling else {
            voiceMessage = "Another local voice setup is running. Try again when it finishes."
            return false
        }
        isPreparingVoices = true
        defer { isPreparingVoices = false }
        voiceMessage = nil

        do {
            await refreshVoiceStatus()
            for engine in [LocalVoiceEngine.pocket, .tinyasr] {
                let choice = voiceChoice(for: engine)
                if case .explicitOther(let label) = choice {
                    voiceMessage = "Keeping your explicit \(label) choice for \(engine == .kitten ? "speech" : "dictation")."
                    continue
                }
                if !voices.state(for: engine).ready {
                    voices.setup(engine, language: language(for: engine))
                    while voices.isInstalling || voices.state(for: engine).installing {
                        try Task.checkCancellation()
                        try await Task.sleep(nanoseconds: 20_000_000)
                    }
                    try Task.checkCancellation()
                    await voices.refresh(engine, language: language(for: engine))
                }
                selectReadyVoice(engine)
            }
            // Kitten remains the lightweight fallback if Pocket is unavailable or the user explicitly chose it.
            if !isSelected(.pocket) { selectReadyVoice(.kitten) }
        } catch is CancellationError {
            voiceMessage = "Local voice preparation stopped."
            return false
        } catch {
            voiceMessage = error.localizedDescription
            return false
        }

        let ready = (isSelected(.pocket) || isSelected(.kitten)) && isSelected(.tinyasr)
        if ready {
            voiceMessage = isSelected(.pocket) ? "Pocket TTS and tinyASR are ready for full-duplex Wanda."
                                               : "KittenTTS and tinyASR are ready for Wanda."
        } else if voiceMessage == nil {
            let problems = [LocalVoiceEngine.pocket, .tinyasr].filter { !voices.state(for: $0).ready }
                .map { voices.state(for: $0).detail }.filter { !$0.isEmpty }
            voiceMessage = problems.isEmpty ? "Local voice is not ready yet." : problems.joined(separator: " · ")
        }
        return ready
    }

    // MARK: Labels for WandaController / WandaView

    var modelStatusLabel: String {
        if isRefreshing, currentRecommendation == nil { return "Looking for ready private local models…" }
        if let currentRecommendation { return "Recommended: \(currentRecommendation.summary)" }
        if configuredLocalRouteCount == 0 { return "No private local/LAN model route is configured." }
        if lastRefresh == nil { return "Private local model readiness has not been checked." }
        return "No configured private local/LAN model is ready right now."
    }

    var modelDetailLabel: String {
        if let currentRecommendation { return currentRecommendation.detailLabel }
        let detail = candidates.first(where: { !$0.status.isReady })?.status.detail
        return detail ?? "Wanda will not fall back to a cloud route through this recommender."
    }

    var modelActionLabel: String {
        guard let currentRecommendation else { return "No Ready Private Model" }
        if appliedRecommendation?.routeID == currentRecommendation.routeID,
           appliedRecommendation?.actualModel == currentRecommendation.actualModel {
            return "Using \(currentRecommendation.nickname)"
        }
        return "Use \(currentRecommendation.nickname)"
    }

    var voiceStatusLabel: String {
        if isPreparingVoices { return "Preparing Pocket TTS and tinyASR…" }
        let pocketReady = voices.state(for: .pocket).ready
        let kittenReady = voices.state(for: .kitten).ready
        let tinyReady = voices.state(for: .tinyasr).ready
        if isSelected(.pocket), isSelected(.tinyasr), pocketReady, tinyReady {
            return "Full-duplex voice ready · Pocket TTS + tinyASR"
        }
        if isSelected(.kitten), isSelected(.tinyasr), kittenReady, tinyReady {
            return "Local voice ready · KittenTTS + tinyASR"
        }
        if pocketReady, tinyReady { return "Pocket TTS + tinyASR are installed and ready" }
        if pocketReady || kittenReady || tinyReady { return "One or more local voice engines are ready" }
        return "Pocket TTS + tinyASR need setup"
    }

    var voiceDetailLabel: String {
        if let voiceMessage { return voiceMessage }
        let pending = [LocalVoiceEngine.pocket, .tinyasr].filter { !voices.state(for: $0).ready }
        if pending.isEmpty { return "Private, on-device speech after the one-time downloads." }
        return pending.map { "\($0.label): \(voices.state(for: $0).detail)" }.joined(separator: " · ")
    }

    var voiceActionLabel: String {
        if isSelected(.pocket), isSelected(.tinyasr) { return "Full-Duplex Local Voice Selected" }
        if isSelected(.kitten), isSelected(.tinyasr) { return "Local Voice Selected" }
        if voices.state(for: .pocket).ready, voices.state(for: .tinyasr).ready {
            return "Use Pocket TTS + tinyASR"
        }
        return canPrepareRecommendedVoices ? "Prepare Pocket TTS + tinyASR" : "Keeping Your Voice Choices"
    }

    var canPrepareRecommendedVoices: Bool {
        ![LocalVoiceEngine.pocket, .tinyasr].allSatisfy {
            if case .explicitOther = voiceChoice(for: $0) { return true }
            return false
        }
    }

    // MARK: Spark read-only metadata

    private func overlaySpark(_ status: WandaLocalRouteStatus, route: ProviderProfile) -> WandaLocalRouteStatus {
        guard let box = spark?.box(serving: route) else { return status }
        var merged = status
        if box.isSwitching {
            merged.isReady = false
            merged.isSwitching = true
            merged.detail = "\(box.name) is switching models; Wanda will not choose it until the active model is ready."
            return merged
        }
        // A stale Swapper response must not overwrite the live model endpoint's answer.
        guard box.isOnline, let active = box.status?.activeModel else { return merged }
        merged.serverName = box.name
        merged.modelTitle = active.title
        merged.contextWindow = active.window > 0 ? active.window : merged.contextWindow
        if let vision = active.vision { merged.vision = vision }
        if let measured = active.measured?.decode, measured > 0 {
            merged.decodeTokensPerSecond = measured
            merged.speedIsMeasured = true
        } else if let published = active.perf?.decode, published > 0, active.perf?.estimate != true {
            merged.decodeTokensPerSecond = published
            merged.speedIsMeasured = false
        }
        if merged.isReady {
            guard active.running, active.healthy else {
                merged.isReady = false
                merged.detail = "\(box.name) reports that \(active.title) is not running and healthy."
                return merged
            }
            if !active.served_id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                merged.actualModel = active.served_id
            }
        }
        return merged
    }

    // MARK: Voice preference ownership

    private enum VoiceChoice: Equatable {
        case automatic
        case explicitTarget
        case explicitOther(String)
    }

    private func target(_ engine: LocalVoiceEngine) -> String {
        switch engine {
        case .pocket: SpeechVoiceEngine.pocketTTS.rawValue
        case .kitten: SpeechVoiceEngine.kittenTTS.rawValue
        case .tinyasr: DictationEngine.tinyASR.rawValue
        case .neutts: SpeechVoiceEngine.neuTTS.rawValue
        }
    }

    private func preferenceKey(_ engine: LocalVoiceEngine) -> String {
        engine == .tinyasr ? DictationSettings.engineKey : ReadAloudSettings.engineKey
    }

    private func automaticKey(_ engine: LocalVoiceEngine) -> String {
        engine == .tinyasr ? Self.automaticDictationKey : Self.automaticSpeechKey
    }

    private func language(for engine: LocalVoiceEngine) -> String {
        engine == .tinyasr ? (defaults.string(forKey: DictationSettings.localeKey) ?? "") : "en"
    }

    private func currentLabel(_ engine: LocalVoiceEngine) -> String {
        let value = defaults.string(forKey: preferenceKey(engine))
        if engine != .tinyasr {
            return SpeechVoiceEngine(rawValue: value ?? "")?.label ?? "System"
        }
        return DictationEngine(rawValue: value ?? "")?.label ?? "Apple"
    }

    private func voiceChoice(for engine: LocalVoiceEngine) -> VoiceChoice {
        let key = preferenceKey(engine), wanted = target(engine)
        guard defaults.object(forKey: key) != nil else { return .automatic }
        let current = defaults.string(forKey: key)
        // Values written by this service remain automatic across launches. A later different value is the user's override.
        if engine == .pocket, current == SpeechVoiceEngine.kittenTTS.rawValue {
            let automatic = defaults.string(forKey: automaticKey(engine))
            // 0.27 selected Kitten + tinyASR before Pocket existed, but had no automatic-choice marker. Upgrade that
            // exact legacy pair once Pocket is ready; any other speech choice remains a deliberate user override.
            if automatic == SpeechVoiceEngine.kittenTTS.rawValue { return .automatic }
            if automatic == nil,
               defaults.string(forKey: DictationSettings.engineKey) == DictationEngine.tinyASR.rawValue,
               defaults.string(forKey: Self.automaticDictationKey) == nil { return .automatic }
        }
        if current == wanted, defaults.string(forKey: automaticKey(engine)) == wanted { return .automatic }
        return current == wanted ? .explicitTarget : .explicitOther(currentLabel(engine))
    }

    private func selectReadyVoice(_ engine: LocalVoiceEngine) {
        guard voices.state(for: engine).ready else { return }
        switch voiceChoice(for: engine) {
        case .automatic:
            defaults.set(target(engine), forKey: preferenceKey(engine))
            defaults.set(target(engine), forKey: automaticKey(engine))
            if engine == .pocket {
                let chosen = defaults.string(forKey: ReadAloudSettings.pocketVoiceKey)
                if chosen == nil || defaults.string(forKey: Self.automaticPocketVoiceKey) == chosen {
                    defaults.set(PocketVoiceOption.default.id, forKey: ReadAloudSettings.pocketVoiceKey)
                    defaults.set(PocketVoiceOption.default.id, forKey: Self.automaticPocketVoiceKey)
                }
            }
        case .explicitTarget:
            break
        case .explicitOther:
            break
        }
    }

    private func selectReadyVoicesWithoutSetup() {
        if voices.state(for: .pocket).ready { selectReadyVoice(.pocket) }
        if !isSelected(.pocket) { selectReadyVoice(.kitten) }
        selectReadyVoice(.tinyasr)
    }

    private func isSelected(_ engine: LocalVoiceEngine) -> Bool {
        voices.state(for: engine).ready && defaults.string(forKey: preferenceKey(engine)) == target(engine)
    }

    private func refreshVoiceStatus() async {
        await voices.refresh(.pocket, language: language(for: .pocket))
        await voices.refresh(.kitten, language: language(for: .kitten))
        await voices.refresh(.tinyasr, language: language(for: .tinyasr))
    }
}
