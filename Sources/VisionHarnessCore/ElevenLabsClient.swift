import Foundation

// MARK: - ElevenLabs
//
// Text to speech with the user's ElevenLabs key: the account check Settings runs (GET /v1/user/subscription, which
// also says how many characters are left), the voice list (GET /v2/voices) and speech itself
// (POST /v1/text-to-speech/{voice_id}, which answers with the audio). The key travels in the `xi-api-key` header and
// nowhere else. The legacy default voices (George, Rachel, ...) expire at the end of 2026, so no voice id is hard-coded
// except the fallback, one of ElevenLabs' suggested replacements; the picker lists the account's own voices.

/// One voice the account can use.
public struct ElevenLabsVoice: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    /// premade, cloned, generated, professional.
    public var category: String?

    public init(id: String, name: String, category: String? = nil) {
        self.id = id
        self.name = name
        self.category = category
    }
}

/// A speech model ElevenLabs offers, with the most characters one request may carry.
public struct ElevenLabsModel: Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var characterLimit: Int

    public init(id: String, name: String, characterLimit: Int) {
        self.id = id
        self.name = name
        self.characterLimit = characterLimit
    }
}

/// What the account check found.
public struct ElevenLabsAccount: Equatable, Sendable {
    public var tier: String?
    public var status: String?
    public var charactersUsed: Int?
    public var characterLimit: Int?
    public var resetsAt: Date?
    /// True when the key works but may not read the account (a key limited to some endpoints).
    public var limitedKey: Bool = false

    public init(tier: String? = nil, status: String? = nil, charactersUsed: Int? = nil, characterLimit: Int? = nil,
                resetsAt: Date? = nil, limitedKey: Bool = false) {
        self.tier = tier
        self.status = status
        self.charactersUsed = charactersUsed
        self.characterLimit = characterLimit
        self.resetsAt = resetsAt
        self.limitedKey = limitedKey
    }

    /// "Creator plan · 12,000 of 275,000 characters used · resets 3 Jan 2027".
    public var summary: String {
        if limitedKey { return "The key works. It may not read the account, so its plan and characters aren't shown." }
        var parts: [String] = []
        if let tier, !tier.isEmpty { parts.append("\(tier.prefix(1).uppercased() + tier.dropFirst()) plan") }
        if let used = charactersUsed, let limit = characterLimit {
            parts.append("\(used.formatted()) of \(limit.formatted()) characters used")
        }
        if let resetsAt { parts.append("resets \(resetsAt.formatted(date: .abbreviated, time: .omitted))") }
        if let status, !["active", "free", "trialing"].contains(status) { parts.append("status: \(status)") }
        return parts.isEmpty ? "The key works." : parts.joined(separator: " · ")
    }
}

public struct ElevenLabsClient: Sendable {
    public static let service = "ElevenLabs"
    public static let defaultBaseURL = URL(string: "https://api.elevenlabs.io")!

    /// The speech models offered, fastest and cheapest first. The deprecated turbo ids are left out.
    public static let models: [ElevenLabsModel] = [
        ElevenLabsModel(id: "eleven_flash_v2_5", name: "Flash v2.5 (fast, half price)", characterLimit: 40_000),
        ElevenLabsModel(id: "eleven_v4_turbo", name: "v4 Turbo (fast, expressive)", characterLimit: 40_000),
        ElevenLabsModel(id: "eleven_v4", name: "v4 (best quality)", characterLimit: 100_000),
        ElevenLabsModel(id: "eleven_multilingual_v2", name: "Multilingual v2 (steady long-form)", characterLimit: 10_000),
        ElevenLabsModel(id: "eleven_v3", name: "v3", characterLimit: 5_000),
    ]
    public static let defaultModel = "eleven_flash_v2_5"
    /// Eldrin: ElevenLabs' suggested replacement for George, used when no voice was chosen.
    public static let fallbackVoice = ElevenLabsVoice(id: "6WwXjDDEMyNmFG95zycZ", name: "Eldrin", category: "premade")
    public static let defaultFormat = "mp3_44100_128"

    public let key: String
    public let baseURL: URL
    let session: URLSession

    public init(key: String, baseURL: URL = ElevenLabsClient.defaultBaseURL, protocolClasses: [AnyClass]? = nil) {
        self.key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        self.baseURL = baseURL
        self.session = IntegrationHTTP.session(protocolClasses: protocolClasses)
    }

    /// The most characters `model` takes in one request (the smallest limit for one it doesn't know).
    public static func characterLimit(_ model: String) -> Int {
        models.first { $0.id == model }?.characterLimit ?? 5_000
    }

    // MARK: Requests

    private func request(_ path: String, query: [URLQueryItem] = [], method: String = "GET") -> URLRequest {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    public func subscriptionRequest() -> URLRequest { request("v1/user/subscription") }

    public func modelsRequest() -> URLRequest { request("v1/models") }

    public func voicesRequest(pageSize: Int = 100, nextPageToken: String? = nil) -> URLRequest {
        var query = [URLQueryItem(name: "page_size", value: String(min(max(pageSize, 1), 100)))]
        if let nextPageToken { query.append(URLQueryItem(name: "next_page_token", value: nextPageToken)) }
        return request("v2/voices", query: query)
    }

    public func speechRequest(text: String, voiceID: String, model: String = ElevenLabsClient.defaultModel,
                              format: String = ElevenLabsClient.defaultFormat) -> URLRequest {
        let voice = voiceID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? voiceID
        var request = request("v1/text-to-speech/\(voice)", query: [URLQueryItem(name: "output_format", value: format)],
                              method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        let body: [String: Any] = ["text": text, "model_id": model]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    // MARK: Calls

    /// Check the key: the account's plan and characters, or — for a key that may not read the account — that it
    /// works at all (GET /v1/models).
    public func check() async throws -> ElevenLabsAccount {
        guard !key.isEmpty else { throw IntegrationError("No ElevenLabs key is saved.") }
        do {
            let (data, _) = try await IntegrationHTTP.send(subscriptionRequest(), session: session, service: Self.service)
            return Self.account(data)
        } catch let error as IntegrationError where error.status == 403 {
            // A key limited to some endpoints can be refused the account and still make speech.
            _ = try await IntegrationHTTP.send(modelsRequest(), session: session, service: Self.service)
            return ElevenLabsAccount(limitedKey: true)
        }
    }

    static func account(_ data: Data) -> ElevenLabsAccount {
        let object = IntegrationHTTP.json(data) ?? [:]
        let reset = (object["next_character_count_reset_unix"] as? NSNumber)?.doubleValue
        return ElevenLabsAccount(tier: object["tier"] as? String, status: object["status"] as? String,
                                 charactersUsed: (object["character_count"] as? NSNumber)?.intValue,
                                 characterLimit: (object["character_limit"] as? NSNumber)?.intValue,
                                 resetsAt: reset.map { Date(timeIntervalSince1970: $0) })
    }

    /// Every voice the account can use (up to `maxPages` pages of 100), by name.
    public func voices(maxPages: Int = 5) async throws -> [ElevenLabsVoice] {
        guard !key.isEmpty else { throw IntegrationError("No ElevenLabs key is saved.") }
        var found: [ElevenLabsVoice] = []
        var token: String?
        for _ in 0..<max(1, maxPages) {
            let (data, _) = try await IntegrationHTTP.send(voicesRequest(nextPageToken: token), session: session,
                                                           service: Self.service)
            let page = Self.voices(data)
            found += page.voices
            guard page.more, let next = page.next, next != token else { break }
            token = next
        }
        var seen = Set<String>()
        return found.filter { seen.insert($0.id).inserted }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func voices(_ data: Data) -> (voices: [ElevenLabsVoice], more: Bool, next: String?) {
        let object = IntegrationHTTP.json(data) ?? [:]
        let voices = (object["voices"] as? [[String: Any]] ?? []).compactMap { entry -> ElevenLabsVoice? in
            guard let id = entry["voice_id"] as? String, !id.isEmpty else { return nil }
            return ElevenLabsVoice(id: id, name: (entry["name"] as? String) ?? id, category: entry["category"] as? String)
        }
        return (voices, object["has_more"] as? Bool ?? false, object["next_page_token"] as? String)
    }

    /// Speech for `text` as audio (MP3 unless `format` says otherwise). Text past the model's limit is cut at the last
    /// sentence that fits.
    public func speech(text: String, voiceID: String?, model: String?, format: String = defaultFormat) async throws -> Data {
        guard !key.isEmpty else { throw IntegrationError("No ElevenLabs key is saved.") }
        let model = (model?.isEmpty ?? true) ? Self.defaultModel : model!
        let voice = (voiceID?.isEmpty ?? true) ? Self.fallbackVoice.id : voiceID!
        let fitted = Self.fit(text, limit: Self.characterLimit(model))
        guard !fitted.isEmpty else { throw IntegrationError("There's no text to speak.") }
        let (data, _) = try await IntegrationHTTP.send(speechRequest(text: fitted, voiceID: voice, model: model, format: format),
                                                       session: session, service: Self.service)
        guard !data.isEmpty else { throw IntegrationError("ElevenLabs sent back no audio.") }
        return data
    }

    /// `text`, cut to at most `limit` characters at the end of a sentence where there is one.
    static func fit(_ text: String, limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        let head = String(trimmed.prefix(limit))
        if let end = head.lastIndex(where: { ".!?\n".contains($0) }), head.distance(from: head.startIndex, to: end) > limit / 2 {
            return String(head[...end])
        }
        return head
    }
}
