import Foundation
import CryptoKit
import Security

// MARK: - Credential vault
//
// API keys, tokens and passwords the agent may use without ever seeing them.
//
// - Values are encrypted at rest in the macOS Keychain (one item holds them
//   all, so a rebuilt app asks for Keychain access at most once). Everything
//   else — name, description, tags, a SHA-256 fingerprint — lives in a plain
//   JSON file, so searching the vault never touches a secret.
// - The model finds credentials with `vault_search` (names, descriptions,
//   fingerprints; never values) and writes `{{vault:NAME}}` wherever a value
//   belongs in a tool call — a shell command, a file it writes, a URL or
//   header. The engine substitutes the real value just before the tool runs
//   and scrubs every vault value out of every tool result, so a secret never
//   reaches the model, the transcript, or the logs.
// - Each credential says whether the agent may use it freely, must ask first
//   (once per chat), or may never use it.
// - The user opens the vault to browse, search, reveal ("show the value
//   behind the fingerprint"), copy, edit and delete.
// - A credential can also carry a one-time code setup (an `otpauth://` URI,
//   for two-factor sign-in) and private notes. Both are secrets: they live in
//   the same Keychain item as the values, under their own keys, and the
//   metadata only records that they exist. Neither ever reaches the agent.

public struct VaultEntry: Codable, Identifiable, Hashable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case apiKey, token, password, other
        public var label: String {
            switch self {
            case .apiKey: "API key"
            case .token: "Token"
            case .password: "Password"
            case .other: "Other"
            }
        }
    }

    /// What the agent may do with the credential.
    public enum AgentAccess: String, Codable, CaseIterable, Sendable {
        /// Use it whenever a task needs it.
        case allowed
        /// Ask the user the first time a chat uses it.
        case ask
        /// Never hand it to the agent (it can still see that it exists).
        case never
        public var label: String {
            switch self {
            case .allowed: "Agent may use"
            case .ask: "Ask first"
            case .never: "Never"
            }
        }
    }

    public var id: String
    /// The handle the agent writes: `{{vault:NAME}}`. Letters, digits, `_`, `-`, `.`.
    public var name: String
    public var kind: Kind
    public var description: String
    public var tags: [String]
    /// Account / login the credential belongs to, when there is one.
    public var username: String?
    /// Where it's used ("https://api.openai.com").
    public var url: String?
    /// The folder it was filed under ("Work/Cloud"), e.g. by an imported password manager.
    public var folder: String?
    /// A one-time code setup is stored with it (the secret is in the Keychain).
    public var hasOneTimeCode: Bool
    /// Private notes are stored with it (the text is in the Keychain).
    public var hasNotes: Bool
    /// "sha256:1a2b3c4d5e6f" — identifies the value without revealing it. Empty when the
    /// credential holds only a one-time code and no password.
    public var fingerprint: String
    public var access: AgentAccess
    public var createdAt: Date
    public var updatedAt: Date
    public var lastUsedAt: Date?
    public var useCount: Int

    public init(id: String = UUID().uuidString, name: String, kind: Kind = .apiKey, description: String = "",
                tags: [String] = [], username: String? = nil, url: String? = nil, folder: String? = nil,
                hasOneTimeCode: Bool = false, hasNotes: Bool = false, fingerprint: String,
                access: AgentAccess = .allowed, createdAt: Date = .now, updatedAt: Date = .now,
                lastUsedAt: Date? = nil, useCount: Int = 0) {
        self.id = id
        self.name = name
        self.kind = kind
        self.description = description
        self.tags = tags
        self.username = username
        self.url = url
        self.folder = folder
        self.hasOneTimeCode = hasOneTimeCode
        self.hasNotes = hasNotes
        self.fingerprint = fingerprint
        self.access = access
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastUsedAt = lastUsedAt
        self.useCount = useCount
    }

    /// Reads a `vault.json` written before folders, one-time codes and notes
    /// existed: those fields are simply absent there.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decode(Kind.self, forKey: .kind)
        description = try c.decode(String.self, forKey: .description)
        tags = try c.decode([String].self, forKey: .tags)
        username = try c.decodeIfPresent(String.self, forKey: .username)
        url = try c.decodeIfPresent(String.self, forKey: .url)
        folder = try c.decodeIfPresent(String.self, forKey: .folder)
        hasOneTimeCode = try c.decodeIfPresent(Bool.self, forKey: .hasOneTimeCode) ?? false
        hasNotes = try c.decodeIfPresent(Bool.self, forKey: .hasNotes) ?? false
        fingerprint = try c.decode(String.self, forKey: .fingerprint)
        access = try c.decode(AgentAccess.self, forKey: .access)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        lastUsedAt = try c.decodeIfPresent(Date.self, forKey: .lastUsedAt)
        useCount = try c.decode(Int.self, forKey: .useCount)
    }

    /// The placeholder the agent writes to use this credential.
    public var placeholder: String { "{{vault:\(name)}}" }

    /// Every word a search can match, lowercased.
    public var haystack: String {
        ([name, kind.label, description, username ?? "", url ?? "", folder ?? "", fingerprint] + tags)
            .joined(separator: " ").lowercased()
    }
}

/// Where the secret values live. The app uses the Keychain; tests use memory.
public protocol SecretBlobStore: Sendable {
    func load() throws -> Data?
    func save(_ data: Data) throws
    /// Remove the stored values (none stored is not an error).
    func delete() throws
}

public enum VaultError: LocalizedError, Equatable {
    case invalidName(String)
    case duplicateName(String)
    case emptyValue
    case notFound(String)
    case keychain(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .invalidName(let n): "“\(n)” isn't a usable name — use letters, digits, _ - or . (e.g. OPENAI_API_KEY)."
        case .duplicateName(let n): "There is already a credential named \(n)."
        case .emptyValue: "The secret value is empty."
        case .notFound(let n): "No credential named \(n)."
        case .keychain(let status): "The Keychain refused the operation (\(status))."
        }
    }
}

/// The macOS Keychain, one generic-password item holding every value.
public struct KeychainBlobStore: SecretBlobStore {
    public let service: String
    public let account: String

    public init(service: String = AppIdentity.KeychainService.vault, account: String = "secrets") {
        self.service = service
        self.account = account
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    public func load() throws -> Data? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw VaultError.keychain(status) }
        return out as? Data
    }

    public func save(_ data: Data) throws {
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw VaultError.keychain(update) }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrLabel as String] = "\(AppIdentity.name) credential vault"
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw VaultError.keychain(status) }
    }

    public func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw VaultError.keychain(status) }
    }
}

/// Values in memory only (tests).
public final class MemoryBlobStore: SecretBlobStore, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    public init() {}
    public func load() throws -> Data? { lock.withLock { data } }
    public func save(_ data: Data) throws { lock.withLock { self.data = data } }
    public func delete() throws { lock.withLock { data = nil } }
}

/// What the engine learns when it looks a credential up.
public enum VaultLookup: Equatable, Sendable {
    case value(String, access: VaultEntry.AgentAccess)
    case missing
}

/// The credential vault. Thread-safe; shared by the UI and every engine.
public final class CredentialVault: @unchecked Sendable {
    private let lock = NSLock()
    private let metadataURL: URL
    private let store: any SecretBlobStore
    private var entries: [VaultEntry] = []
    /// Decrypted values by entry id, loaded from the store on first need.
    private var values: [String: String]?
    /// Bumped on every change (the UI and the system prompt follow it). Read under the lock: a change may be
    /// written from a background task while the main thread reads it.
    public var revision: Int { lock.withLock { _revision } }
    private var _revision = 0

    public init(directory: URL, store: any SecretBlobStore = AppSecrets.vault) {
        self.metadataURL = directory.appendingPathComponent("vault.json")
        self.store = store
        if let data = try? Data(contentsOf: metadataURL),
           let decoded = try? JSONDecoder().decode([VaultEntry].self, from: data) {
            entries = decoded
        }
    }

    // MARK: Reading

    /// Every entry, by name (case ignored). Each name is lowercased once, not once per comparison.
    public var all: [VaultEntry] {
        lock.withLock { entries.map { ($0.name.lowercased(), $0) }.sorted { $0.0 < $1.0 }.map(\.1) }
    }
    public var isEmpty: Bool { lock.withLock { entries.isEmpty } }

    public func entry(named name: String) -> VaultEntry? {
        lock.withLock { entries.first { $0.name.caseInsensitiveCompare(name) == .orderedSame } }
    }

    /// Entries matching every word of `query` (name, kind, description, tags,
    /// username, URL, fingerprint). An empty query matches everything.
    public func search(_ query: String) -> [VaultEntry] {
        let words = Self.searchWords(query)
        let sorted = all
        guard !words.isEmpty else { return sorted }
        return sorted.filter { entry in
            let haystack = entry.haystack
            return words.allSatisfy { haystack.contains($0) }
        }
    }

    /// A search's words: lowercased, split on spaces and commas.
    public static func searchWords(_ query: String) -> [String] {
        query.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
    }

    /// The secret value (for the engine's substitution and the UI's reveal).
    public func value(for id: String) throws -> String? {
        try lock.withLock {
            try loadValuesLocked()
            return values?[id]
        }
    }

    /// Look a credential up by the name the agent wrote.
    public func lookup(_ name: String) -> VaultLookup {
        guard let entry = entry(named: name), let value = try? value(for: entry.id), !value.isEmpty else { return .missing }
        return .value(value, access: entry.access)
    }

    /// Every (name, value) pair, longest value first — for scrubbing tool
    /// output. Empty (without touching the Keychain) when the vault is empty.
    public func valuesForRedaction() -> [(name: String, value: String)] {
        lock.withLock {
            guard !entries.isEmpty, (try? loadValuesLocked()) != nil, let values else { return [] }
            return entries.compactMap { e in values[e.id].map { (e.name, $0) } }
                .filter { $0.value.count >= 4 }
                .sorted { $0.value.count > $1.value.count }
        }
    }

    // MARK: Writing

    /// Add a credential. `value` may be empty only when a one-time code comes with it
    /// (an authenticator-only entry).
    @discardableResult
    public func add(name: String, value: String, kind: VaultEntry.Kind = .apiKey, description: String = "",
                    tags: [String] = [], username: String? = nil, url: String? = nil, folder: String? = nil,
                    notes: String? = nil, oneTimeCode: OneTimeCode? = nil,
                    access: VaultEntry.AgentAccess = .allowed) throws -> VaultEntry {
        let draft = VaultDraft(name: name, value: value, kind: kind, description: description, tags: tags,
                               username: username, url: url, folder: folder, notes: notes,
                               oneTimeCode: oneTimeCode, access: access)
        return try addAll([draft])[0]
    }

    /// Add (or, for a draft with `replacing`, overwrite) many credentials with one
    /// Keychain write — an import of hundreds of records asks the Keychain once.
    /// Every draft is checked before anything is written: one bad name or a name
    /// already taken stops the whole batch.
    @discardableResult
    public func addAll(_ drafts: [VaultDraft]) throws -> [VaultEntry] {
        try lock.withLock {
            var taken = Set(entries.map { $0.name.lowercased() })
            for draft in drafts {
                if let id = draft.replacing, let old = entries.first(where: { $0.id == id }) {
                    taken.remove(old.name.lowercased())
                }
            }
            var prepared: [(draft: VaultDraft, name: String)] = []
            for draft in drafts {
                let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard Self.isValidName(name) else { throw VaultError.invalidName(name) }
                guard !draft.value.isEmpty || draft.oneTimeCode != nil else { throw VaultError.emptyValue }
                guard taken.insert(name.lowercased()).inserted else { throw VaultError.duplicateName(name) }
                prepared.append((draft, name))
            }
            try loadValuesLocked()
            var newValues = values ?? [:]
            var newEntries = entries
            var result: [VaultEntry] = []
            for (draft, name) in prepared {
                let notes = draft.notes?.nilIfBlank
                var entry = VaultEntry(name: name, kind: draft.kind, description: draft.description,
                                       tags: Self.clean(draft.tags), username: draft.username?.nilIfBlank,
                                       url: draft.url?.nilIfBlank, folder: draft.folder?.nilIfBlank,
                                       hasOneTimeCode: draft.oneTimeCode != nil, hasNotes: notes != nil,
                                       fingerprint: draft.value.isEmpty ? "" : Self.fingerprint(draft.value),
                                       access: draft.access)
                if let id = draft.replacing, let i = newEntries.firstIndex(where: { $0.id == id }) {
                    // Keep the identity and the usage history of the entry being replaced.
                    let old = newEntries[i]
                    entry.id = old.id
                    entry.createdAt = old.createdAt
                    entry.lastUsedAt = old.lastUsedAt
                    entry.useCount = old.useCount
                    newEntries[i] = entry
                } else {
                    newEntries.append(entry)
                }
                newValues[entry.id] = draft.value
                newValues[Self.oneTimeCodeKey(entry.id)] = draft.oneTimeCode?.uri
                newValues[Self.notesKey(entry.id)] = notes
                result.append(entry)
            }
            try saveValuesLocked(newValues)
            entries = newEntries
            try persistLocked()
            return result
        }
    }

    /// Update a credential's details, and its value when `value` is given.
    public func update(_ updated: VaultEntry, value: String? = nil) throws {
        let name = updated.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidName(name) else { throw VaultError.invalidName(name) }
        if let value, value.isEmpty { throw VaultError.emptyValue }
        try lock.withLock {
            guard let i = entries.firstIndex(where: { $0.id == updated.id }) else { throw VaultError.notFound(updated.name) }
            guard !entries.contains(where: { $0.id != updated.id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw VaultError.duplicateName(name)
            }
            var e = updated
            e.name = name
            e.tags = Self.clean(e.tags)
            e.username = e.username?.nilIfBlank
            e.url = e.url?.nilIfBlank
            e.folder = e.folder?.nilIfBlank
            // Only setOneTimeCode / setNotes change these (they follow the Keychain).
            e.hasOneTimeCode = entries[i].hasOneTimeCode
            e.hasNotes = entries[i].hasNotes
            e.updatedAt = .now
            if let value {
                try loadValuesLocked()
                var newValues = values ?? [:]
                newValues[e.id] = value
                try saveValuesLocked(newValues)
                e.fingerprint = Self.fingerprint(value)
            }
            entries[i] = e
            try persistLocked()
        }
    }

    public func delete(id: String) throws {
        try lock.withLock {
            guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
            try loadValuesLocked()
            var newValues = values ?? [:]
            newValues[id] = nil
            newValues[Self.oneTimeCodeKey(id)] = nil
            newValues[Self.notesKey(id)] = nil
            try saveValuesLocked(newValues)
            entries.remove(at: i)
            try persistLocked()
        }
    }

    // MARK: One-time codes and notes

    /// The one-time code setup stored with a credential, if any (UI only — never the agent).
    public func oneTimeCode(for id: String) throws -> OneTimeCode? {
        try lock.withLock {
            try loadValuesLocked()
            return values?[Self.oneTimeCodeKey(id)].flatMap(OneTimeCode.init)
        }
    }

    /// The private notes stored with a credential, if any (UI only — never the agent).
    public func notes(for id: String) throws -> String? {
        try lock.withLock {
            try loadValuesLocked()
            return values?[Self.notesKey(id)]
        }
    }

    /// Store, replace or (with nil) remove a credential's one-time code setup.
    public func setOneTimeCode(_ code: OneTimeCode?, for id: String) throws {
        try setExtra(Self.oneTimeCodeKey(id), to: code?.uri, for: id) { $0.hasOneTimeCode = code != nil }
    }

    /// Store, replace or (with nil or blank text) remove a credential's notes.
    public func setNotes(_ notes: String?, for id: String) throws {
        let text = notes?.nilIfBlank == nil ? nil : notes
        try setExtra(Self.notesKey(id), to: text, for: id) { $0.hasNotes = text != nil }
    }

    private func setExtra(_ key: String, to value: String?, for id: String, mark: (inout VaultEntry) -> Void) throws {
        try lock.withLock {
            guard let i = entries.firstIndex(where: { $0.id == id }) else { throw VaultError.notFound(id) }
            var e = entries[i]
            mark(&e)
            if value == nil, e.fingerprint.isEmpty, !e.hasOneTimeCode { throw VaultError.emptyValue }
            try loadValuesLocked()
            var newValues = values ?? [:]
            newValues[key] = value
            try saveValuesLocked(newValues)
            e.updatedAt = .now
            entries[i] = e
            try persistLocked()
        }
    }

    /// Record that the agent used a credential.
    public func noteUse(_ name: String) {
        lock.withLock {
            guard let i = entries.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return }
            entries[i].lastUsedAt = .now
            entries[i].useCount += 1
            try? persistLocked()
        }
    }

    // MARK: Helpers

    /// "sha256:" + the first 12 hex digits of the value's SHA-256.
    public static func fingerprint(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return "sha256:" + digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    public static func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 80 else { return false }
        return name.unicodeScalars.allSatisfy(isNameScalar)
    }

    private static func isNameScalar(_ s: Unicode.Scalar) -> Bool {
        CharacterSet.alphanumerics.contains(s) || "_-.".unicodeScalars.contains(s)
    }

    /// A usable vault name made from free text ("GitHub (work)" → "GitHub_work"),
    /// not in `taken` (lower-cased names): "_2", "_3"… is added when it is.
    /// Only ASCII letters and digits are kept (accents and other scripts are transliterated
    /// first, "Café" → "Cafe"): the agent's `{{vault:NAME}}` placeholder matches no others.
    public static func usableName(from text: String, taken: Set<String>, fallback: String = "CREDENTIAL") -> String {
        let latin = text.applyingTransform(.toLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false) ?? text
        var base = ""
        for scalar in latin.unicodeScalars {
            if scalar.isASCII, isNameScalar(scalar) {
                base.unicodeScalars.append(scalar)
            } else if !base.hasSuffix("_") {
                base += "_"
            }
        }
        base = base.trimmingCharacters(in: CharacterSet(charactersIn: "_-."))
        if base.isEmpty { base = fallback }
        base = String(base.prefix(72))
        var candidate = base
        var n = 2
        while taken.contains(candidate.lowercased()) {
            candidate = "\(base)_\(n)"
            n += 1
        }
        return candidate
    }

    /// Where a credential's one-time code setup and notes sit in the Keychain item,
    /// beside the values (which are keyed by the bare entry id).
    static func oneTimeCodeKey(_ id: String) -> String { "totp:" + id }
    static func notesKey(_ id: String) -> String { "notes:" + id }

    private static func clean(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        return tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private func loadValuesLocked() throws {
        guard values == nil else { return }
        if let data = try store.load() {
            values = (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
        } else {
            values = [:]
        }
    }

    private func saveValuesLocked(_ newValues: [String: String]) throws {
        let data = try JSONEncoder().encode(newValues)
        try store.save(data)
        values = newValues
    }

    private func persistLocked() throws {
        _revision += 1
        try FileManager.default.createDirectory(at: metadataURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(entries)
        try data.write(to: metadataURL, options: .atomic)
    }
}

// MARK: - Drafts

/// A credential about to be added — by an import, or by `CredentialVault.add`.
public struct VaultDraft: Sendable {
    public var name: String
    public var value: String
    public var kind: VaultEntry.Kind
    public var description: String
    public var tags: [String]
    public var username: String?
    public var url: String?
    public var folder: String?
    public var notes: String?
    public var oneTimeCode: OneTimeCode?
    public var access: VaultEntry.AgentAccess
    /// The id of an existing entry this draft overwrites (keeping its id and history).
    public var replacing: String?

    public init(name: String, value: String, kind: VaultEntry.Kind = .apiKey, description: String = "",
                tags: [String] = [], username: String? = nil, url: String? = nil, folder: String? = nil,
                notes: String? = nil, oneTimeCode: OneTimeCode? = nil, access: VaultEntry.AgentAccess = .allowed,
                replacing: String? = nil) {
        self.name = name
        self.value = value
        self.kind = kind
        self.description = description
        self.tags = tags
        self.username = username
        self.url = url
        self.folder = folder
        self.notes = notes
        self.oneTimeCode = oneTimeCode
        self.access = access
        self.replacing = replacing
    }
}

// MARK: - Placeholders

/// `{{vault:NAME}}` in tool arguments: found, substituted, and scrubbed back.
public enum VaultPlaceholders {
    static let pattern = try! NSRegularExpression(pattern: #"\{\{\s*vault:([A-Za-z0-9_.\-]+)\s*\}\}"#)

    /// The credential names a tool call refers to, in order, without repeats.
    public static func names(in text: String) -> [String] {
        let range = NSRange(text.startIndex..., in: text)
        var seen = Set<String>()
        return pattern.matches(in: text, range: range).compactMap { m -> String? in
            guard let r = Range(m.range(at: 1), in: text) else { return nil }
            let name = String(text[r])
            return seen.insert(name.lowercased()).inserted ? name : nil
        }
    }

    /// Replace each placeholder in a JSON-encoded argument string with its
    /// value, escaped so the JSON stays valid.
    public static func substitute(in json: String, values: [String: String]) -> String {
        let range = NSRange(json.startIndex..., in: json)
        var out = json
        for m in pattern.matches(in: json, range: range).reversed() {
            guard let whole = Range(m.range, in: out), let nameRange = Range(m.range(at: 1), in: json) else { continue }
            let name = String(json[nameRange])
            guard let value = values.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame })?.value else { continue }
            out.replaceSubrange(whole, with: jsonEscaped(value))
        }
        return out
    }

    /// Replace every vault value in `text` with `[vault:NAME]`.
    public static func redact(_ text: String, values: [(name: String, value: String)]) -> String {
        var out = text
        for (name, value) in values where out.contains(value) {
            out = out.replacingOccurrences(of: value, with: "[vault:\(name)]")
        }
        return out
    }

    /// A string's contents as they appear inside a JSON string literal.
    static func jsonEscaped(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes]),
              let s = String(data: data, encoding: .utf8) else { return value }
        // ["…"] → …
        return String(s.dropFirst(2).dropLast(2))
    }
}

// MARK: - The vault_search tool

public struct VaultSearchTool: ToolExecutor {
    public static let name = "vault_search"
    public static let spec = ToolSpec(
        name: name,
        description: "Search the user's credential vault (API keys, tokens, passwords) by name, service, tag or description. Returns names, descriptions and fingerprints — never values. To use a credential, write {{vault:NAME}} where the value goes in any tool call (a shell command, a file you write, a URL or header); the harness substitutes the real value when the tool runs and hides it from results. Never ask the user to paste a secret that is in the vault.",
        parameters: #"{"type":"object","properties":{"query":{"type":"string","description":"Words to match, e.g. 'openai' or 'stripe test'. Empty lists everything."}}}"#
    )

    public let vault: CredentialVault
    public init(vault: CredentialVault) { self.vault = vault }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let query = (Self.string(args, "query") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hits = vault.search(query)
        guard !hits.isEmpty else {
            let total = vault.all.count
            return ToolResult(output: total == 0
                ? "The vault is empty. Ask the user to add the credential in the Credentials Vault (⌘⇧K) — never ask them to paste it into chat."
                : "No credential matches “\(query)” (\(total) in the vault). Try a broader word, or an empty query to list them all.")
        }
        var lines = ["\(hits.count) credential\(hits.count == 1 ? "" : "s"):"]
        for e in hits.prefix(50) {
            var line = "- \(e.placeholder) — \(e.kind.label)"
            if !e.description.isEmpty { line += ": \(e.description)" }
            var details: [String] = []
            if let u = e.username { details.append("user \(u)") }
            if let url = e.url { details.append(url) }
            if let folder = e.folder { details.append("folder \(folder)") }
            if !e.tags.isEmpty { details.append("tags " + e.tags.joined(separator: ", ")) }
            details.append(e.fingerprint.isEmpty ? "no password stored" : e.fingerprint)
            switch e.access {
            case .allowed: break
            case .ask: details.append("asks the user before first use")
            case .never: details.append("NOT available to the agent")
            }
            line += " (" + details.joined(separator: "; ") + ")"
            lines.append(line)
        }
        if hits.count > 50 { lines.append("… \(hits.count - 50) more; narrow the query.") }
        lines.append("Use one by writing its placeholder, e.g. export API_KEY={{vault:\(hits[0].name)}} in a shell command.")
        return ToolResult(output: lines.joined(separator: "\n"))
    }
}

/// Which credentials this chat has been allowed to use (for "ask first").
public final class VaultGrants: @unchecked Sendable {
    private let lock = NSLock()
    private var granted: Set<String> = []
    public init() {}
    public func has(_ name: String) -> Bool { lock.withLock { granted.contains(name.lowercased()) } }
    public func grant(_ name: String) { lock.withLock { _ = granted.insert(name.lowercased()) } }
}

private extension String {
    var nilIfBlank: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
