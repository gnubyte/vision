import Foundation

// MARK: - Integrations
//
// Services the agent's tools call that aren't model routes: ElevenLabs (speech) and Meshy (3D models). Each has an
// API key, kept in the Keychain under `AppIdentity.KeychainService.integrations` with the integration's id as the
// account. A key is never written to the settings file or a log, never shown whole (see `Integration.mask`), and
// never put in front of the model: the tools read it when they run and send it only to the service it belongs to.
// The tools are offered only while their key is set (see `ToolRegistry.integrationTools`).

/// One service Vision can call with the user's own API key.
public enum Integration: String, CaseIterable, Codable, Sendable, Hashable, Identifiable {
    case elevenLabs = "elevenlabs"
    case meshy

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .elevenLabs: "ElevenLabs"
        case .meshy: "Meshy"
        }
    }

    /// What it does for the agent, in a line.
    public var summary: String {
        switch self {
        case .elevenLabs: "Speech from text in ElevenLabs voices: Read Aloud can use one, and the agent can save speech as an .mp3 (elevenlabs_speech)."
        case .meshy: "3D models from a prompt or a picture: the agent can make one and save it to the project as .glb, .fbx, .obj or .usdz (meshy_generate_3d). Spends Meshy credits."
        }
    }

    /// Where the user makes a key.
    public var keyPage: URL {
        switch self {
        case .elevenLabs: URL(string: "https://elevenlabs.io/app/developers/api-keys")!
        case .meshy: URL(string: "https://www.meshy.ai/developers/keys")!
        }
    }

    /// What a key looks like, and what the service needs before it gives one.
    public var keyHint: String {
        switch self {
        case .elevenLabs: "An ElevenLabs API key (MCP and API ▸ API Keys). A key limited to some endpoints works if it may use text to speech and voices."
        case .meshy: "A Meshy API key, starting msy_. Making keys needs the Pro plan or higher."
        }
    }

    /// The tool the integration adds.
    public var toolName: String {
        switch self {
        case .elevenLabs: ElevenLabsSpeechTool.name
        case .meshy: MeshyGenerate3DTool.name
        }
    }

    /// Something wrong with a pasted key that can be told without asking the service; nil when it looks fine.
    public static func keyProblem(_ raw: String, for integration: Integration) -> String? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty { return "Paste a key first." }
        if key.contains(where: \.isWhitespace) { return "A key has no spaces in it; check what was pasted." }
        switch integration {
        case .elevenLabs:
            // ElevenLabs doesn't publish a prefix, so none is enforced; a Meshy key in the wrong place is still caught.
            if key.hasPrefix("msy_") { return "That looks like a Meshy key (msy_…). Paste it under Meshy instead." }
        case .meshy:
            if key == MeshyClient.retiredTestKey { return "That's Meshy's old shared test key, retired in September 2026. Make a key of your own." }
            if !key.hasPrefix("msy_") { return "Meshy keys start with msy_. Check you copied the whole key." }
        }
        return nil
    }

    /// The key as it may be shown: its last four characters and nothing else.
    public static func mask(_ key: String) -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 8 else { return trimmed.isEmpty ? "" : "••••" }
        return "••••" + String(trimmed.suffix(4))
    }
}

/// What testing a key came to: whether it works, and what to show (the account's quota, or what went wrong).
public struct IntegrationCheck: Equatable, Sendable {
    public var ok: Bool
    public var message: String

    public init(ok: Bool, message: String) {
        self.ok = ok
        self.message = message
    }

    /// Ask the service whether `key` works, with its cheapest call: ElevenLabs' subscription (characters left), Meshy's
    /// balance (free). Never throws; never puts the key in the message.
    public static func run(_ integration: Integration, key: String, protocolClasses: [AnyClass]? = nil) async -> IntegrationCheck {
        if let problem = Integration.keyProblem(key, for: integration) { return IntegrationCheck(ok: false, message: problem) }
        do {
            switch integration {
            case .elevenLabs:
                let account = try await ElevenLabsClient(key: key, protocolClasses: protocolClasses).check()
                return IntegrationCheck(ok: true, message: account.summary)
            case .meshy:
                let balance = try await MeshyClient(key: key, protocolClasses: protocolClasses).balance()
                return IntegrationCheck(ok: true, message: balance.summary)
            }
        } catch {
            return IntegrationCheck(ok: false, message: error.localizedDescription)
        }
    }
}

/// The integrations' keys, in a secret store (the Keychain in the app, memory in tests).
public struct IntegrationKeys: Sendable {
    public static let service = AppIdentity.KeychainService.integrations
    public let store: any SecretStore

    public init(store: any SecretStore) {
        self.store = store
    }

    /// The saved key, trimmed; nil when there is none (or it couldn't be read).
    public func key(for integration: Integration) -> String? {
        let value = store.read(service: Self.service, account: integration.rawValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty ?? true) ? nil : value
    }

    public func hasKey(_ integration: Integration) -> Bool { key(for: integration) != nil }

    /// Save a key, or remove it when `key` is nil or blank.
    public func setKey(_ key: String?, for integration: Integration) {
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines)
        store.write((trimmed?.isEmpty ?? true) ? nil : trimmed, service: Self.service, account: integration.rawValue)
    }

    /// The integrations whose key is saved.
    public var configured: Set<Integration> {
        Set(Integration.allCases.filter(hasKey))
    }
}

/// A call to an integration that didn't work, said so the user (or the model) knows what to do next. The key is
/// never part of the message.
public struct IntegrationError: Error, LocalizedError, Equatable, Sendable {
    public var message: String
    /// The HTTP status, when the service answered.
    public var status: Int?

    public init(_ message: String, status: Int? = nil) {
        self.message = message
        self.status = status
    }

    public var errorDescription: String? { message }

    /// The service refused the key itself (as opposed to one request).
    public var isBadKey: Bool { status == 401 }
}

/// Shared HTTP plumbing for the integration clients.
enum IntegrationHTTP {
    /// The session every integration call shares: ephemeral (no cookies or cache on disk), saying which app calls.
    private static let shared = makeSession(protocolClasses: nil)

    /// The shared session, or a session of its own with test stubs in front when given.
    static func session(protocolClasses: [AnyClass]?) -> URLSession {
        guard let protocolClasses else { return shared }
        return makeSession(protocolClasses: protocolClasses)
    }

    private static func makeSession(protocolClasses: [AnyClass]?) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        configuration.httpAdditionalHeaders = ["User-Agent": AppIdentity.userAgent]
        if let protocolClasses { configuration.protocolClasses = protocolClasses + (configuration.protocolClasses ?? []) }
        return URLSession(configuration: configuration)
    }

    /// Send `request`; the body and response on a 2xx, an `IntegrationError` otherwise.
    static func send(_ request: URLRequest, session: URLSession, service: String) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw IntegrationError("Couldn't reach \(service): \(error.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse else {
            throw IntegrationError("\(service) sent something that isn't an HTTP answer.")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw IntegrationError(failure(status: http.statusCode, body: data, service: service), status: http.statusCode)
        }
        return (data, http)
    }

    /// What a refusal means, with the service's own words when it gave any.
    static func failure(status: Int, body: Data, service: String) -> String {
        let detail = serviceMessage(body).map { " (\($0))" } ?? ""
        switch status {
        case 401: return "\(service) didn't accept the API key\(detail). Check it in Settings ▸ Integrations."
        case 402: return "\(service) says the account is out of credits or needs a paid plan\(detail)."
        case 403: return "\(service) refused this request\(detail). The key may be limited to some endpoints or IP addresses."
        case 404: return "\(service) has no such thing\(detail)."
        case 422, 400: return "\(service) didn't accept the request\(detail)."
        case 429: return "\(service) is rate limiting this key\(detail). Wait a moment and try again."
        default: return "\(service) answered HTTP \(status)\(detail)."
        }
    }

    /// The message in an error body: `{"message"}`, `{"detail":{"message"}}`, `{"detail":"..."}`, `{"error"}`.
    static func serviceMessage(_ body: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            let text = String(decoding: body.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty || text.hasPrefix("<") ? nil : text
        }
        if let message = object["message"] as? String { return message }
        if let detail = object["detail"] as? [String: Any], let message = detail["message"] as? String { return message }
        if let detail = object["detail"] as? String { return detail }
        if let error = object["error"] as? String { return error }
        if let error = object["error"] as? [String: Any], let message = error["message"] as? String { return message }
        return nil
    }

    static func json(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

// MARK: - Where generated files go

/// Paths the integration tools write to.
enum IntegrationFiles {
    /// A file name from free text: lowercase words joined by dashes, at most `limit` characters ("a-red-fox").
    static func slug(_ text: String, limit: Int = 40) -> String {
        var out = ""
        var dash = false
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar), scalar.isASCII {
                out.unicodeScalars.append(scalar)
                dash = false
            } else if !dash, !out.isEmpty {
                out.append("-")
                dash = true
            }
            if out.count >= limit { break }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "untitled" : out
    }

    /// `preferred` resolved against the project, or `<folder>/<slug>.<ext>` under it when none was given; a path that
    /// names a folder (ends in "/" or is one) gets the file name added. An existing file is never replaced: a number is
    /// added instead ("fox-2.glb").
    static func destination(_ preferred: String?, folder: String, name: String, ext: String,
                            policy: PermissionPolicy) -> URL {
        let raw = preferred?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var url: URL
        if raw.isEmpty {
            url = policy.resolve("\(folder)/\(name).\(ext)").url
        } else {
            url = policy.resolve(raw).url
            var isDir: ObjCBool = false
            if raw.hasSuffix("/") || (FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue) {
                url = url.appendingPathComponent("\(name).\(ext)")
            } else if url.pathExtension.lowercased() != ext {
                url = url.appendingPathExtension(ext)
            }
        }
        return unused(url)
    }

    /// `url`, or the first "name-N.ext" beside it that doesn't exist yet.
    static func unused(_ url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        let folder = url.deletingLastPathComponent()
        for n in 2...999 {
            let candidate = folder.appendingPathComponent(ext.isEmpty ? "\(base)-\(n)" : "\(base)-\(n).\(ext)")
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return folder.appendingPathComponent("\(base)-\(UUID().uuidString.prefix(8)).\(ext)")
    }

    /// Write `data` to `url`, making its folder first.
    static func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// `url` as the user reads it: relative to the project when it is inside it.
    static func shown(_ url: URL, policy: PermissionPolicy) -> String {
        let root = PermissionPolicy.withoutPrivate(policy.workspaceRoot.path)
        let path = PermissionPolicy.withoutPrivate(url.standardizedFileURL.path)
        return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
    }
}
