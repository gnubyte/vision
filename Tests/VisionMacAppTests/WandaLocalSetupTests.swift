import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

private actor FakeWandaRouteProbe: WandaLocalRouteProbing {
    private var statuses: [String: WandaLocalRouteStatus]
    private var calls: [ProviderProfile] = []
    private let delayNanoseconds: UInt64

    init(statuses: [String: WandaLocalRouteStatus], delayNanoseconds: UInt64 = 0) {
        self.statuses = statuses
        self.delayNanoseconds = delayNanoseconds
    }

    func probe(_ route: ProviderProfile) async -> WandaLocalRouteStatus {
        if delayNanoseconds > 0 { try? await Task.sleep(nanoseconds: delayNanoseconds) }
        calls.append(route)
        return statuses[route.routeID] ?? .unavailable("No fake answer for \(route.name).")
    }

    func callSnapshot() -> [ProviderProfile] { calls }
    func set(_ status: WandaLocalRouteStatus, for routeID: String) { statuses[routeID] = status }
}

@MainActor
private final class FakeWandaVoiceController: WandaLocalVoiceControlling {
    private(set) var states: [LocalVoiceEngine: LocalVoiceUIState] = [:]
    private(set) var refreshCalls: [LocalVoiceEngine] = []
    private(set) var setupCalls: [LocalVoiceEngine] = []
    var setupSucceeds: [LocalVoiceEngine: Bool] = [:]
    var isInstalling = false

    init(ready: Set<LocalVoiceEngine> = []) {
        for engine in [LocalVoiceEngine.pocket, .kitten, .tinyasr, .neutts] {
            states[engine] = LocalVoiceUIState(ready: ready.contains(engine), checking: false, installing: false,
                                               detail: ready.contains(engine) ? "Ready" : "Not installed", log: [])
        }
    }

    func state(for engine: LocalVoiceEngine) -> LocalVoiceUIState { states[engine] ?? LocalVoiceUIState() }

    func refresh(_ engine: LocalVoiceEngine, language: String) async {
        refreshCalls.append(engine)
        var state = state(for: engine)
        state.checking = false
        states[engine] = state
    }

    func setup(_ engine: LocalVoiceEngine, language: String) {
        setupCalls.append(engine)
        var state = state(for: engine)
        if setupSucceeds[engine] != false {
            state.ready = true
            state.detail = "Ready"
        } else {
            state.ready = false
            state.detail = "Fake download failed"
        }
        state.installing = false
        states[engine] = state
    }
}

@MainActor
final class WandaLocalSetupTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!
    private var config: AppConfig!
    private var voices: FakeWandaVoiceController!
    private var applied: [WandaModelRecommendation] = []
    private var transport: AppTransport?
    private var temporaryDirectory: URL?

    override func setUp() async throws {
        suite = ThrowawayDefaults.suiteName("vision-wanda-local-setup")
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        config = AppConfig(defaults: defaults, secrets: MemorySecretStore())
        voices = FakeWandaVoiceController()
        applied = []
    }

    override func tearDown() async throws {
        transport?.stopAll()
        transport = nil
        SparkSwapperClient.protocolClassesForTesting = nil
        if let suite { ThrowawayDefaults.remove(suite) }
        if let temporaryDirectory { try? FileManager.default.removeItem(at: temporaryDirectory) }
        temporaryDirectory = nil
        voices = nil
        config = nil
        defaults = nil
    }

    private func local(name: String = "Local", model: String = "qwen3:8b",
                       host: String = "127.0.0.1:11434", kind: ProviderProfile.Kind = .ollama,
                       vision: Bool? = nil, enabled: Bool? = nil, isPrivate: Bool? = nil) -> ProviderProfile {
        ProviderProfile(kind: kind, name: name, baseURL: "http://\(host)/v1", model: model,
                        vision: vision, enabled: enabled, isPrivate: isPrivate)
    }

    private func cloud(name: String = "Cloud", model: String = "gpt-4o") -> ProviderProfile {
        ProviderProfile(kind: .openAI, name: name, baseURL: "https://api.openai.com/v1", model: model, isPrivate: nil)
    }

    private func service(routes: [ProviderProfile], statuses: [String: WandaLocalRouteStatus],
                         active: ProviderProfile? = nil, spark: SparkController? = nil)
        -> (WandaLocalSetup, FakeWandaRouteProbe) {
        config.providers = routes
        config.activeRoute = active?.routeID
        let probe = FakeWandaRouteProbe(statuses: statuses)
        let setup = WandaLocalSetup(config: config, spark: spark, voices: voices, defaults: defaults,
                                    routeProbe: probe, onApplyModel: { self.applied.append($0) })
        return (setup, probe)
    }

    func testReadyQwen4BeatsCloudAndTextOnlyOllamaAndApplyIsWandaOnly() async throws {
        let cloud = cloud()
        let ollama = local(name: "Ollama", model: "qwen3:8b", vision: false)
        let spark = local(name: "DGX Spark", model: "stale-alias", host: "spark.local:11443", kind: .openAICompat)
        let statuses = [
            ollama.routeID: WandaLocalRouteStatus.ready(actualModel: "qwen3:8b", tools: true, vision: false),
            spark.routeID: WandaLocalRouteStatus.ready(actualModel: "qwen4-35b-a3b", tools: true, vision: true,
                                                       contextWindow: 262_144, decodeTokensPerSecond: 70,
                                                       speedIsMeasured: true, modelTitle: "Qwen4 35B-A3B",
                                                       serverName: "DGX Spark"),
        ]
        let (setup, probe) = service(routes: [cloud, ollama, spark], statuses: statuses, active: cloud)
        let originalRoutes = config.providers

        XCTAssertNil(setup.recommendation())
        let initialCalls = await probe.callSnapshot()
        XCTAssertEqual(initialCalls.count, 0, "init and recommendation must not touch the network")
        await setup.refresh()

        let recommendation = try XCTUnwrap(setup.recommendation())
        XCTAssertEqual(recommendation.nickname, "DGX Spark")
        XCTAssertEqual(recommendation.actualModel, "qwen4-35b-a3b")
        XCTAssertEqual(recommendation.configuredModel, "stale-alias")
        XCTAssertEqual(recommendation.routeID, spark.routeID)
        XCTAssertTrue(recommendation.isPrivate)
        XCTAssertEqual(recommendation.tools, .supported)
        XCTAssertEqual(recommendation.vision, .supported)
        XCTAssertEqual(recommendation.decodeTokensPerSecond, 70)
        XCTAssertTrue(recommendation.speedIsMeasured)
        XCTAssertEqual(recommendation.resolvedRoute.model, "qwen4-35b-a3b")
        XCTAssertTrue(recommendation.detailLabel.contains("Private local/LAN"))
        XCTAssertTrue(recommendation.detailLabel.contains("70 tok/s measured"))
        let probedRouteIDs = await probe.callSnapshot().map(\.routeID).sorted()
        XCTAssertEqual(probedRouteIDs, [ollama.routeID, spark.routeID].sorted(),
                       "cloud routes must not even be probed by the private recommender")

        let returned = await setup.applyRecommendedModel()
        XCTAssertEqual(returned, recommendation)
        XCTAssertEqual(applied, [recommendation])
        XCTAssertEqual(config.activeRoute, cloud.routeID, "Wanda application must not change the global chat route")
        XCTAssertEqual(config.providers, originalRoutes, "application must not create or rewrite providers")
        XCTAssertEqual(setup.modelActionLabel, "Using DGX Spark")
    }

    func testSwitchingQwen4IsExcludedAndReadyAtomicChatQwenWins() async throws {
        let spark = local(name: "DGX Spark", model: "qwen4", host: "spark.local:11443", kind: .openAICompat)
        let atomic = local(name: "Atomic Chat", model: "qwen3:14b", host: "127.0.0.1:8765", kind: .openAICompat,
                           vision: true)
        let statuses = [
            spark.routeID: WandaLocalRouteStatus(isReady: true, actualModel: "qwen4-35b-a3b", isSwitching: true),
            atomic.routeID: WandaLocalRouteStatus.ready(actualModel: "qwen3:14b", tools: true, vision: true),
        ]
        let (setup, _) = service(routes: [spark, atomic], statuses: statuses)
        await setup.refresh()
        XCTAssertEqual(setup.recommendation()?.routeID, atomic.routeID)
        XCTAssertEqual(setup.recommendation()?.nickname, "Atomic Chat")
        XCTAssertEqual(setup.recommendation()?.actualModel, "qwen3:14b")
    }

    func testNoReadyLocalNeverFallsBackToGlobalCloud() async throws {
        let cloud = cloud()
        let offline = local(name: "Offline Ollama")
        let (setup, _) = service(routes: [cloud, offline],
                                 statuses: [offline.routeID: .unavailable("Connection refused")], active: cloud)
        await setup.refresh()
        XCTAssertNil(setup.recommendation())
        let unavailable = await setup.applyRecommendedModel()
        XCTAssertNil(unavailable)
        XCTAssertTrue(applied.isEmpty)
        XCTAssertEqual(config.activeRoute, cloud.routeID)
        XCTAssertEqual(setup.modelStatusLabel, "No configured private local/LAN model is ready right now.")
        XCTAssertEqual(setup.modelDetailLabel, "Connection refused")
    }

    func testNoConfiguredLocalRouteHasGracefulLabel() async throws {
        let cloud = cloud()
        let (setup, probe) = service(routes: [cloud], statuses: [:], active: cloud)
        await setup.refresh()
        XCTAssertNil(setup.recommendation())
        XCTAssertEqual(setup.configuredLocalRouteCount, 0)
        XCTAssertEqual(setup.modelStatusLabel, "No private local/LAN model route is configured.")
        let calls = await probe.callSnapshot()
        XCTAssertEqual(calls.count, 0)
    }

    func testTextOnlyReadyOllamaIsHonestLastResort() async throws {
        let ollama = local(vision: false)
        let (setup, _) = service(routes: [ollama], statuses: [
            ollama.routeID: .ready(actualModel: "qwen3:8b", tools: true, vision: false),
        ])
        await setup.refresh()
        let recommendation = try XCTUnwrap(setup.recommendation())
        XCTAssertEqual(recommendation.vision, .unsupported)
        XCTAssertEqual(recommendation.capabilityLabel, "Tools likely · Text only")
    }

    func testKnownToolFamilyOutranksUnknownAndUnknownIsNotOverclaimed() {
        let known = local(name: "Known", model: "mistral:7b", host: "localhost:8001", kind: .openAICompat)
        let unknown = local(name: "Unknown", model: "custom-chat", host: "localhost:8002", kind: .openAICompat)
        let knownCandidate = WandaLocalRouteCandidate(route: known, status: .ready(actualModel: known.model))
        let unknownCandidate = WandaLocalRouteCandidate(route: unknown, status: .ready(actualModel: unknown.model))
        XCTAssertEqual(knownCandidate.tools, .supported)
        XCTAssertEqual(unknownCandidate.tools, .unknown)
        XCTAssertEqual(WandaLocalRecommendationPolicy.recommendation(from: [unknownCandidate, knownCandidate])?.routeID,
                       known.routeID)
        XCTAssertEqual(WandaLocalRecommendationPolicy.recommendation(from: [unknownCandidate])?.tools, .unknown)
    }

    func testEligibilityRejectsDisabledExplicitlyPublicAndGuardianChatOnlyRoutes() {
        let disabled = local(name: "Disabled", enabled: false)
        let explicitlyPublic = local(name: "Public by choice", isPrivate: false)
        var cloudMarkedPrivate = cloud(name: "Not actually local")
        cloudMarkedPrivate.isPrivate = true
        var guardian = ProviderProfile(kind: .guardian, name: "Guardian chat", baseURL: "http://localhost:9000/v1",
                                       model: "local:node:qwen3")
        guardian.guardianProxied = nil
        let candidates = [disabled, explicitlyPublic, cloudMarkedPrivate, guardian].map {
            WandaLocalRouteCandidate(route: $0, status: .ready(actualModel: $0.model, tools: true, vision: true))
        }
        XCTAssertNil(WandaLocalRecommendationPolicy.recommendation(from: candidates))
    }

    func testLiveProbeActualModelResolutionRejectsStaleMultiModelRoute() {
        XCTAssertEqual(WandaLiveRouteProbe.actualModel(configured: "qwen4", served: ["qwen4"]), "qwen4")
        XCTAssertEqual(WandaLiveRouteProbe.actualModel(configured: "QWEN4", served: ["qwen4"]), "qwen4")
        XCTAssertEqual(WandaLiveRouteProbe.actualModel(configured: "Qwen/qwen4", served: ["qwen4"]), "qwen4")
        XCTAssertEqual(WandaLiveRouteProbe.actualModel(configured: "old-alias", served: ["qwen4-35b-a3b"]),
                       "qwen4-35b-a3b")
        XCTAssertNil(WandaLiveRouteProbe.actualModel(configured: "stale", served: ["qwen4", "qwen3-vl"]))
    }

    func testRefreshProbesOnlyEnabledExistingPrivateRoutesAndUsesOnlyTheirExistingKeys() async throws {
        let cloud = cloud()
        let disabled = local(name: "Disabled", enabled: false)
        let enabled = local(name: "Atomic Chat", model: "qwen3:14b", host: "localhost:8765", kind: .openAICompat)
        config.setAPIKey("already-configured-key", for: enabled)
        let (setup, probe) = service(routes: [cloud, disabled, enabled], statuses: [
            enabled.routeID: .ready(actualModel: "qwen3:14b"),
        ])
        let originalCount = config.providers.count
        await setup.refresh()
        let calls = await probe.callSnapshot()
        XCTAssertEqual(calls.map(\.routeID), [enabled.routeID])
        XCTAssertEqual(calls.first?.apiKey, "already-configured-key")
        XCTAssertEqual(config.providers.count, originalCount)
        XCTAssertNil(setup.recommendation()?.route.apiKey, "recommendations do not carry the probed key around")
    }

    func testInitAndRefreshNeverInstallVoiceAndRefreshSelectsReadyVoice() async throws {
        config.providers = []
        config.activeRoute = nil
        voices = FakeWandaVoiceController(ready: [.kitten, .tinyasr])
        let probe = FakeWandaRouteProbe(statuses: [:])
        let setup = WandaLocalSetup(config: config, voices: voices, defaults: defaults, routeProbe: probe)

        XCTAssertTrue(voices.refreshCalls.isEmpty)
        XCTAssertTrue(voices.setupCalls.isEmpty)
        XCTAssertNil(defaults.object(forKey: DictationSettings.engineKey))
        XCTAssertNil(defaults.object(forKey: ReadAloudSettings.engineKey))

        await setup.refresh()
        XCTAssertEqual(voices.refreshCalls, [.pocket, .kitten, .tinyasr])
        XCTAssertTrue(voices.setupCalls.isEmpty)
        XCTAssertEqual(DictationSettings.engine(in: defaults), .tinyASR)
        XCTAssertEqual(ReadAloudSettings.engine(in: defaults), .kittenTTS)
        XCTAssertEqual(defaults.string(forKey: WandaLocalSetup.automaticDictationKey), DictationEngine.tinyASR.rawValue)
        XCTAssertEqual(defaults.string(forKey: WandaLocalSetup.automaticSpeechKey), SpeechVoiceEngine.kittenTTS.rawValue)
        XCTAssertEqual(setup.voiceStatusLabel, "Local voice ready · KittenTTS + tinyASR")
    }

    func testReadyPocketIsPreferredForAutomaticFullDuplexVoice() async {
        config.providers = []
        config.activeRoute = nil
        voices = FakeWandaVoiceController(ready: [.pocket, .kitten, .tinyasr])
        let setup = WandaLocalSetup(config: config, voices: voices, defaults: defaults,
                                    routeProbe: FakeWandaRouteProbe(statuses: [:]))
        await setup.refresh()
        XCTAssertEqual(ReadAloudSettings.engine(in: defaults), .pocketTTS)
        XCTAssertEqual(DictationSettings.engine(in: defaults), .tinyASR)
        XCTAssertEqual(setup.voiceStatusLabel, "Full-duplex voice ready · Pocket TTS + tinyASR")
    }

    func testLegacyAutomaticKittenAndTinyASRUpgradeToPocketOnlyOnce() async {
        defaults.set(DictationEngine.tinyASR.rawValue, forKey: DictationSettings.engineKey)
        defaults.set(SpeechVoiceEngine.kittenTTS.rawValue, forKey: ReadAloudSettings.engineKey)
        config.providers = []
        config.activeRoute = nil
        voices = FakeWandaVoiceController(ready: [.pocket, .kitten, .tinyasr])
        let setup = WandaLocalSetup(config: config, voices: voices, defaults: defaults,
                                    routeProbe: FakeWandaRouteProbe(statuses: [:]))

        await setup.refresh()
        XCTAssertEqual(ReadAloudSettings.engine(in: defaults), .pocketTTS)
        XCTAssertEqual(defaults.string(forKey: WandaLocalSetup.automaticSpeechKey), SpeechVoiceEngine.pocketTTS.rawValue)

        // A later deliberate switch back to Kitten is an override, not another legacy migration.
        defaults.set(SpeechVoiceEngine.kittenTTS.rawValue, forKey: ReadAloudSettings.engineKey)
        await setup.refresh()
        XCTAssertEqual(ReadAloudSettings.engine(in: defaults), .kittenTTS)
    }

    func testPocketFailureFallsBackToReadyKittenWithoutInstallingItAgain() async {
        config.providers = []
        config.activeRoute = nil
        voices = FakeWandaVoiceController(ready: [.kitten])
        voices.setupSucceeds[.pocket] = false
        let setup = WandaLocalSetup(config: config, voices: voices, defaults: defaults,
                                    routeProbe: FakeWandaRouteProbe(statuses: [:]))
        let ready = await setup.prepareRecommendedVoices()
        XCTAssertTrue(ready)
        XCTAssertEqual(voices.setupCalls, [.pocket, .tinyasr])
        XCTAssertEqual(ReadAloudSettings.engine(in: defaults), .kittenTTS)
        XCTAssertEqual(DictationSettings.engine(in: defaults), .tinyASR)
    }

    func testRefreshLeavesMissingVoiceUninstalledUntilPrepareIsCalled() async {
        config.providers = []
        config.activeRoute = nil
        let setup = WandaLocalSetup(config: config, voices: voices, defaults: defaults,
                                    routeProbe: FakeWandaRouteProbe(statuses: [:]))
        await setup.refresh()
        XCTAssertTrue(voices.setupCalls.isEmpty)
        XCTAssertNil(defaults.object(forKey: DictationSettings.engineKey))
        XCTAssertNil(defaults.object(forKey: ReadAloudSettings.engineKey))
        XCTAssertEqual(setup.voiceActionLabel, "Prepare Pocket TTS + tinyASR")
    }

    func testPrepareInstallsOnlyMissingUngatedEnginesAndSelectsThem() async throws {
        config.providers = []
        config.activeRoute = nil
        voices = FakeWandaVoiceController(ready: [.pocket, .kitten])
        let setup = WandaLocalSetup(config: config, voices: voices, defaults: defaults,
                                    routeProbe: FakeWandaRouteProbe(statuses: [:]))

        let ready = await setup.prepareRecommendedVoices()
        XCTAssertTrue(ready)
        XCTAssertEqual(voices.setupCalls, [.tinyasr])
        XCTAssertFalse(voices.setupCalls.contains(.neutts), "the gated engine is outside Wanda's automatic setup")
        XCTAssertEqual(DictationSettings.engine(in: defaults), .tinyASR)
        XCTAssertEqual(ReadAloudSettings.engine(in: defaults), .pocketTTS)
        XCTAssertEqual(setup.voiceMessage, "Pocket TTS and tinyASR are ready for full-duplex Wanda.")
    }

    func testExplicitVoiceOverridesArePreservedAndDoNotTriggerUnwantedSetup() async {
        defaults.set(DictationEngine.apple.rawValue, forKey: DictationSettings.engineKey)
        defaults.set(SpeechVoiceEngine.elevenLabs.rawValue, forKey: ReadAloudSettings.engineKey)
        config.providers = []
        config.activeRoute = nil
        let setup = WandaLocalSetup(config: config, voices: voices, defaults: defaults,
                                    routeProbe: FakeWandaRouteProbe(statuses: [:]))

        XCTAssertFalse(setup.canPrepareRecommendedVoices)
        let prepared = await setup.prepareRecommendedVoices()
        XCTAssertFalse(prepared)
        XCTAssertTrue(voices.setupCalls.isEmpty)
        XCTAssertEqual(DictationSettings.engine(in: defaults), .apple)
        XCTAssertEqual(ReadAloudSettings.engine(in: defaults), .elevenLabs)
        XCTAssertTrue(setup.voiceMessage?.contains("explicit") == true)
        XCTAssertEqual(setup.voiceActionLabel, "Keeping Your Voice Choices")
    }

    func testPrepareRepairsExplicitTinyASRButLeavesExplicitCloudSpeechAlone() async {
        defaults.set(DictationEngine.tinyASR.rawValue, forKey: DictationSettings.engineKey)
        defaults.set(SpeechVoiceEngine.elevenLabs.rawValue, forKey: ReadAloudSettings.engineKey)
        config.providers = []
        config.activeRoute = nil
        let setup = WandaLocalSetup(config: config, voices: voices, defaults: defaults,
                                    routeProbe: FakeWandaRouteProbe(statuses: [:]))

        let prepared = await setup.prepareRecommendedVoices()
        XCTAssertFalse(prepared)
        XCTAssertEqual(voices.setupCalls, [.tinyasr])
        XCTAssertEqual(DictationSettings.engine(in: defaults), .tinyASR)
        XCTAssertEqual(ReadAloudSettings.engine(in: defaults), .elevenLabs)
    }

    func testUserChangingAnAutomaticVoiceValueBecomesAnOverride() async {
        config.providers = []
        config.activeRoute = nil
        voices = FakeWandaVoiceController(ready: [.kitten, .tinyasr])
        let setup = WandaLocalSetup(config: config, voices: voices, defaults: defaults,
                                    routeProbe: FakeWandaRouteProbe(statuses: [:]))
        await setup.refresh()
        XCTAssertEqual(DictationSettings.engine(in: defaults), .tinyASR)

        defaults.set(DictationEngine.apple.rawValue, forKey: DictationSettings.engineKey)
        await setup.refresh()
        XCTAssertEqual(DictationSettings.engine(in: defaults), .apple)
        XCTAssertEqual(ReadAloudSettings.engine(in: defaults), .kittenTTS)
        XCTAssertTrue(voices.setupCalls.isEmpty)
    }

    func testVoiceSetupFailureIsReportedWithoutSelectingBrokenEngine() async {
        voices.setupSucceeds[.pocket] = false
        config.providers = []
        config.activeRoute = nil
        let setup = WandaLocalSetup(config: config, voices: voices, defaults: defaults,
                                    routeProbe: FakeWandaRouteProbe(statuses: [:]))

        let prepared = await setup.prepareRecommendedVoices()
        XCTAssertFalse(prepared)
        XCTAssertEqual(voices.setupCalls, [.pocket, .tinyasr])
        XCTAssertEqual(DictationSettings.engine(in: defaults), .tinyASR)
        XCTAssertNil(defaults.object(forKey: ReadAloudSettings.engineKey))
        XCTAssertTrue(setup.voiceMessage?.contains("Fake download failed") == true)
    }

    func testOneStaleRouteCannotHoldRecommendationBeyondProbeDeadline() async {
        let route = local(name: "Stale", model: "qwen4-35b-a3b")
        config.providers = [route]
        let probe = FakeWandaRouteProbe(statuses: [route.routeID: .ready(actualModel: route.model)],
                                        delayNanoseconds: 6_000_000_000)
        let setup = WandaLocalSetup(config: config, voices: voices, defaults: defaults, routeProbe: probe)
        let started = Date()
        await setup.refresh()
        XCTAssertLessThan(Date().timeIntervalSince(started), 7)
        XCTAssertNil(setup.currentRecommendation)
        XCTAssertTrue(setup.candidates.first?.status.detail?.contains("did not answer") == true)
    }

    func testApplyPerformsInitialReadinessCheckWithoutGlobalMutation() async throws {
        let route = local(name: "Atomic Chat", model: "qwen3:14b", host: "localhost:8765", kind: .openAICompat)
        let (setup, probe) = service(routes: [route], statuses: [route.routeID: .ready(actualModel: route.model)])
        let originalActive = config.activeRoute
        let appliedRecommendation = await setup.applyRecommendedModel()
        let result = try XCTUnwrap(appliedRecommendation)
        XCTAssertEqual(result.routeID, route.routeID)
        let calls = await probe.callSnapshot()
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(applied.map(\.routeID), [route.routeID])
        XCTAssertEqual(config.activeRoute, originalActive)
        XCTAssertNotNil(setup.lastRefresh)
    }

    func testSparkMetadataSuppliesQwen4HealthVisionAndMeasuredSpeedWithoutSwitching() async throws {
        let route = local(name: "Spark route", model: "stale", host: "spark.local:11443", kind: .openAICompat)
        config.providers = [route]
        config.activeRoute = cloud().routeID // not in providers; proves this test never relies on a global route

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wanda-local-spark-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryDirectory = directory
        transport = AppTransport(config: config, log: ConversationLog(dir: directory.appendingPathComponent("log")),
                                 queueFile: directory.appendingPathComponent("queue.json"),
                                 skillLocations: SkillLocations(home: directory, appSupport: directory.appendingPathComponent("support")),
                                 vault: CredentialVault(directory: directory.appendingPathComponent("vault"), store: MemoryBlobStore()))
        let spark = SparkController(config: config, transport: try XCTUnwrap(transport), defaults: defaults,
                                    secrets: MemorySecretStore())
        _ = spark.add(SwapperConnection(name: "DGX Spark", url: "https://spark.local:8999", auth: .token,
                                        apiBase: route.baseURL), secret: "test-token")
        SparkSwapperClient.protocolClassesForTesting = [FakeSwapper.self]
        FakeSwapper.reset { path in
            guard path == "/api/status" else { return .json(404, #"{"error":"unexpected"}"#) }
            return .json(200, #"{"active":"qwen4","busy":false,"models":{"qwen4":{"key":"qwen4","title":"Qwen4 35B-A3B","context":262144,"served_context":262144,"served_id":"qwen4-35b-a3b","vision":true,"running":true,"healthy":true,"measured":{"decode":70}}}}"#)
        }
        let probe = FakeWandaRouteProbe(statuses: [route.routeID: .ready(actualModel: "qwen4-35b-a3b")])
        let setup = WandaLocalSetup(config: config, spark: spark, voices: voices, defaults: defaults, routeProbe: probe)

        await setup.refresh()
        let recommendation = try XCTUnwrap(setup.recommendation())
        XCTAssertEqual(recommendation.nickname, "Spark route")
        XCTAssertEqual(recommendation.actualModel, "qwen4-35b-a3b")
        XCTAssertEqual(recommendation.modelTitle, "Qwen4 35B-A3B")
        XCTAssertEqual(recommendation.serverName, "DGX Spark")
        XCTAssertEqual(recommendation.vision, .supported)
        XCTAssertEqual(recommendation.contextWindow, 262_144)
        XCTAssertEqual(recommendation.decodeTokensPerSecond, 70)
        XCTAssertTrue(recommendation.speedIsMeasured)
        XCTAssertFalse(FakeSwapper.paths.contains { $0.contains("swap") || $0.contains("install") })
    }
}
