import Foundation

// MARK: - Importing a Keeper export
//
// Keeper Security exports a vault as JSON (Settings ▸ Export ▸ JSON) or CSV.
// The JSON comes in two shapes, and real files mix them:
//
// - The classic one: each record has `title`, `login`, `password`,
//   `login_url`, `notes`, a `custom_fields` object ("$oneTimeCode::1",
//   "TFC:Keeper" or any label → value) and `folders` (`{"folder": "A\\B"}` or
//   `{"shared_folder": "Team", "folder": "Sub"}`).
// - The typed one: `fields` and `custom` arrays of `{type, label, value: [...]}`,
//   where a `oneTimeCode` / `otp` field holds the scanned `otpauth://` URI.
//
// Records become `ImportedCredential`s; what can't be stored (no password and
// no one-time code) is listed as skipped. Nothing here logs, and `load(from:)`
// zeroes the bytes it read once they're parsed. The strings that come out are
// ordinary Swift strings and can't be wiped; callers drop them after the import.

/// One login from another password manager, ready to become a vault entry.
public struct ImportedCredential: Equatable, Sendable {
    public var title: String
    public var username: String?
    public var password: String
    public var url: String?
    /// The record's notes, with any extra fields appended as "Label: value" lines.
    public var notes: String?
    /// "Work/Cloud" — backslash-separated Keeper paths become slash-separated.
    public var folder: String?
    public var oneTimeCode: OneTimeCode?
    /// Keeper's record type ("login", "bankCard"…), when the export says.
    public var recordType: String?

    public init(title: String, username: String? = nil, password: String, url: String? = nil, notes: String? = nil,
                folder: String? = nil, oneTimeCode: OneTimeCode? = nil, recordType: String? = nil) {
        self.title = title
        self.username = username
        self.password = password
        self.url = url
        self.notes = notes
        self.folder = folder
        self.oneTimeCode = oneTimeCode
        self.recordType = recordType
    }
}

public enum KeeperImport {
    /// What came out of a file.
    public struct Parsed: Sendable {
        public var records: [ImportedCredential]
        /// Records left out, with why ("Bank PIN — no password or one-time code").
        public var skipped: [Skipped]
        /// One-time code fields whose value couldn't be read (not an otpauth URI or
        /// base32 secret, or a counter-based HOTP code). The record is still imported.
        public var unreadableCodes: Int
    }

    public struct Skipped: Equatable, Sendable {
        public var title: String
        public var reason: String
    }

    public enum ImportError: LocalizedError, Equatable {
        case unreadable
        case noRecords

        public var errorDescription: String? {
            switch self {
            case .unreadable: "This doesn't look like a Keeper export — choose the .json (or .csv) file Keeper's Export made."
            case .noRecords: "The file has no records in it."
            }
        }
    }

    /// Read and parse a file, then zero the bytes read from it.
    public static func load(from url: URL) throws -> Parsed {
        var data = try Data(contentsOf: url)
        defer { data.resetBytes(in: 0..<data.count) }
        return try parse(data)
    }

    /// JSON or CSV, by the first character.
    public static func parse(_ data: Data) throws -> Parsed {
        let first = data.first(where: { !($0 == 0x20 || $0 == 0x0a || $0 == 0x0d || $0 == 0x09 || $0 == 0xef || $0 == 0xbb || $0 == 0xbf) })
        if first == UInt8(ascii: "{") || first == UInt8(ascii: "[") { return try parseJSON(data) }
        return try parseCSV(data)
    }

    // MARK: JSON

    public static func parseJSON(_ data: Data) throws -> Parsed {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { throw ImportError.unreadable }
        let list: [Any]
        if let object = root as? [String: Any] {
            guard let records = object["records"] as? [Any] else { throw ImportError.unreadable }
            list = records
        } else if let array = root as? [Any] {
            list = array
        } else {
            throw ImportError.unreadable
        }
        var builder = Builder()
        for case let record as [String: Any] in list {
            builder.add(jsonRecord: record)
        }
        guard !builder.parsed.records.isEmpty || !builder.parsed.skipped.isEmpty else { throw ImportError.noRecords }
        return builder.parsed
    }

    // MARK: CSV

    /// Keeper's CSV: folder, title, login, password, website address, notes, shared
    /// folder, then custom fields as name, value pairs. A header row is skipped.
    public static func parseCSV(_ data: Data) throws -> Parsed {
        guard let text = String(data: data, encoding: .utf8) else { throw ImportError.unreadable }
        var rows = CSV.rows(text)
        if let header = rows.first?.map({ $0.lowercased() }), header.contains("title"), header.contains("password") {
            rows.removeFirst()
        }
        rows = rows.filter { $0.contains { !$0.isEmpty } }
        guard !rows.isEmpty else { throw ImportError.noRecords }
        guard rows.allSatisfy({ $0.count >= 4 }) else { throw ImportError.unreadable }
        var builder = Builder()
        for row in rows {
            func col(_ i: Int) -> String { i < row.count ? row[i] : "" }
            var extras: [(String, String)] = []
            var i = 7
            while i < row.count {
                extras.append((col(i), col(i + 1)))
                i += 2
            }
            let folder = [col(6), col(0)].map(Builder.folderPath).filter { !$0.isEmpty }.joined(separator: "/")
            builder.finish(title: col(1), username: col(2), password: col(3), url: col(4), notes: col(5),
                           folder: folder, extras: extras, codes: [], recordType: nil)
        }
        return builder.parsed
    }

    // MARK: Building records

    private struct Builder {
        var parsed = Parsed(records: [], skipped: [], unreadableCodes: 0)

        mutating func add(jsonRecord r: [String: Any]) {
            var username = Self.text(r["login"])
            var password = Self.text(r["password"])
            var url = Self.text(r["login_url"]).isEmpty ? Self.text(r["url"]) : Self.text(r["login_url"])
            var codes: [String] = []
            var extras: [(String, String)] = []

            // Classic: "custom_fields": {"$oneTimeCode::1": "otpauth://…", "Security question": "…"}
            if let custom = r["custom_fields"] as? [String: Any] {
                for key in custom.keys.sorted() {
                    let value = Self.text(custom[key])
                    guard !value.isEmpty else { continue }
                    let label = Self.label(fromKey: key)
                    if Self.isCodeLabel(key) || value.lowercased().hasPrefix("otpauth://") {
                        codes.append(value)
                    } else {
                        extras.append((label, value))
                    }
                }
            }

            // Typed: "fields" / "custom": [{"type": "oneTimeCode", "label": "", "value": ["otpauth://…"]}]
            for key in ["fields", "custom"] {
                guard let fields = r[key] as? [[String: Any]] else { continue }
                for field in fields {
                    let type = (field["type"] as? String) ?? ""
                    let label = (field["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? type
                    let value = Self.text(field["value"])
                    guard !value.isEmpty else { continue }
                    switch type.lowercased() {
                    case "login" where username.isEmpty: username = value
                    case "password" where password.isEmpty: password = value
                    case "url" where url.isEmpty: url = value
                    case "onetimecode", "otp", "totp": codes.append(value)
                    case "fileref": continue
                    default:
                        if value.lowercased().hasPrefix("otpauth://") { codes.append(value) } else { extras.append((label, value)) }
                    }
                }
            }

            var folder = ""
            if let folders = r["folders"] as? [[String: Any]], let f = folders.first {
                folder = [Self.text(f["shared_folder"]), Self.text(f["folder"])]
                    .map(Self.folderPath).filter { !$0.isEmpty }.joined(separator: "/")
            }
            finish(title: Self.text(r["title"]), username: username, password: password, url: url,
                   notes: Self.text(r["notes"]), folder: folder, extras: extras, codes: codes,
                   recordType: (r["$type"] as? String) ?? (r["type"] as? String))
        }

        mutating func finish(title: String, username: String, password: String, url: String, notes: String,
                             folder: String, extras: [(String, String)], codes: [String], recordType: String?) {
            var codes = codes
            var extras = extras
            // A CSV keeps the code as a custom pair ("TFC:Keeper", "otpauth://…").
            extras.removeAll { label, value in
                guard Self.isCodeLabel(label) || value.lowercased().hasPrefix("otpauth://") else { return false }
                codes.append(value)
                return true
            }
            var code: OneTimeCode?
            for raw in codes {
                if let parsed = OneTimeCode(raw) {
                    if code == nil { code = parsed }
                } else {
                    parsed.unreadableCodes += 1
                }
            }
            let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayTitle = title.isEmpty ? (url.isEmpty ? "Untitled" : url) : title
            guard !password.isEmpty || code != nil else {
                parsed.skipped.append(Skipped(title: displayTitle, reason: "no password or one-time code"))
                return
            }
            var noteLines: [String] = []
            let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedNotes.isEmpty { noteLines.append(trimmedNotes) }
            let extraLines = extras.filter { !$0.1.isEmpty }.map { "\($0.0.isEmpty ? "Field" : $0.0): \($0.1)" }
            if !extraLines.isEmpty {
                if !noteLines.isEmpty { noteLines.append("") }
                noteLines += extraLines
            }
            parsed.records.append(ImportedCredential(
                title: displayTitle,
                username: username.isEmpty ? nil : username,
                password: password,
                url: url.isEmpty ? nil : url,
                notes: noteLines.isEmpty ? nil : noteLines.joined(separator: "\n"),
                folder: folder.isEmpty ? nil : folder,
                oneTimeCode: code,
                recordType: recordType))
        }

        /// A field value as text: a string, the first non-empty string of an array,
        /// a number, or an object's string parts joined ("first last").
        static func text(_ any: Any?) -> String {
            switch any {
            case let s as String: return s
            case let n as NSNumber: return n.stringValue
            case let a as [Any]:
                let parts = a.map { text($0) }.filter { !$0.isEmpty }
                return parts.first ?? ""
            case let d as [String: Any]:
                return d.keys.sorted().compactMap { d[$0] as? String }.filter { !$0.isEmpty }.joined(separator: " ")
            default: return ""
            }
        }

        /// "$text:Recovery email::1" → "Recovery email"; "$oneTimeCode::1" → "oneTimeCode"; "PIN" → "PIN".
        static func label(fromKey key: String) -> String {
            var k = key
            if let range = k.range(of: "::", options: .backwards) { k = String(k[..<range.lowerBound]) }
            if k.hasPrefix("$") {
                k.removeFirst()
                if let colon = k.firstIndex(of: ":") { k = String(k[k.index(after: colon)...]) }
            }
            return k.isEmpty ? key : k
        }

        /// Labels Keeper gives a scanned two-factor code.
        static func isCodeLabel(_ key: String) -> Bool {
            let k = key.lowercased()
            return k.hasPrefix("$onetimecode") || k.hasPrefix("tfc:") || k == "totp" || k == "otp"
                || k == "onetimecode" || k == "one-time code" || k == "one time code" || k == "2fa"
        }

        /// Keeper separates folder levels with a backslash.
        static func folderPath(_ raw: String) -> String {
            raw.split(separator: "\\").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: "/")
        }
    }
}

// MARK: - CSV

enum CSV {
    /// RFC 4180 rows: quoted fields may hold commas, newlines and doubled quotes.
    static func rows(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var iterator = text.makeIterator()
        var pending: Character?
        while let c = pending ?? iterator.next() {
            pending = nil
            if quoted {
                if c == "\"" {
                    let next = iterator.next()
                    if next == "\"" { field.append("\"") } else { quoted = false; pending = next }
                } else {
                    field.append(c)
                }
                continue
            }
            switch c {
            case "\"" where field.isEmpty: quoted = true
            case ",": row.append(field); field = ""
            case "\n", "\r\n", "\r":
                row.append(field); field = ""
                rows.append(row); row = []
            case "\u{FEFF}" where field.isEmpty && row.isEmpty && rows.isEmpty: continue
            default: field.append(c)
            }
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }
}

// MARK: - Planning an import

/// What importing a list of credentials would do to the vault: which are new,
/// which are already there (same password and username — left out), and which
/// would take a name an existing, different credential has (a conflict, settled
/// by the chosen `ConflictPolicy`). Built from metadata and fingerprints only,
/// so planning never reads a secret out of the Keychain.
public struct VaultImportPlan: Sendable {
    public enum Status: Equatable, Sendable {
        case new
        /// Already in the vault, as this entry name, or earlier in the same file.
        case duplicate(of: String)
        /// The name belongs to a different credential already in the vault, or the same
        /// credential is there without the one-time code the record carries.
        case conflict(existingID: String, existingName: String)
    }

    /// What to do with a conflict.
    public enum ConflictPolicy: String, CaseIterable, Sendable {
        /// Import under a fresh name ("Gmail_2").
        case keepBoth
        /// Overwrite the existing credential (it keeps its id and usage history).
        case replace
        /// Leave the existing credential and drop the imported one.
        case skip

        public var label: String {
            switch self {
            case .keepBoth: "Keep both"
            case .replace: "Replace existing"
            case .skip: "Skip"
            }
        }
    }

    public struct Item: Sendable {
        public var record: ImportedCredential
        /// The vault name the record gets (before conflicts are settled).
        public var name: String
        public var status: Status
    }

    public let items: [Item]
    private let existingNames: Set<String>

    public init(records: [ImportedCredential], existing: [VaultEntry]) {
        var byName: [String: VaultEntry] = [:]
        for e in existing { byName[e.name.lowercased()] = e }
        existingNames = Set(byName.keys)
        var assigned = existingNames
        var seenInFile = Set<String>()
        var items: [Item] = []
        for record in records {
            let fingerprint = record.password.isEmpty ? "" : CredentialVault.fingerprint(record.password)
            let user = record.username?.lowercased()
            let fileKey = [record.title, user ?? "", fingerprint, record.url ?? "",
                           record.oneTimeCode.map { Base32.encode($0.secret) } ?? ""].joined(separator: "\u{1F}")
            if !seenInFile.insert(fileKey).inserted {
                items.append(Item(record: record, name: record.title, status: .duplicate(of: record.title)))
                continue
            }
            let base = CredentialVault.usableName(from: record.title, taken: [], fallback: "KEEPER_RECORD")
            // The same password and login is only the same credential when it is for the same
            // site too (same URL, or the name this title gives): a reused password on another
            // site is a different login and still comes in.
            if !fingerprint.isEmpty,
               let same = existing.first(where: {
                   $0.fingerprint == fingerprint && $0.username?.lowercased() == user
                       && Self.sameSite($0, record: record, base: base)
               }) {
                if record.oneTimeCode != nil, !same.hasOneTimeCode {
                    // Already there, but without the one-time code the export carries: let the
                    // user replace it (and gain the code) rather than silently dropping the code.
                    items.append(Item(record: record, name: same.name,
                                      status: .conflict(existingID: same.id, existingName: same.name)))
                } else {
                    items.append(Item(record: record, name: same.name, status: .duplicate(of: same.name)))
                }
                continue
            }
            if let clash = byName[base.lowercased()] {
                items.append(Item(record: record, name: base, status: .conflict(existingID: clash.id, existingName: clash.name)))
                continue
            }
            let name = CredentialVault.usableName(from: record.title, taken: assigned, fallback: "KEEPER_RECORD")
            assigned.insert(name.lowercased())
            items.append(Item(record: record, name: name, status: .new))
        }
        self.items = items
    }

    /// An existing entry is for the same site as a record when both have the same URL, or
    /// its name is the one the record's title gives ("GitHub_work", or "GitHub_work_2").
    private static func sameSite(_ entry: VaultEntry, record: ImportedCredential, base: String) -> Bool {
        if let a = entry.url?.lowercased(), let b = record.url?.lowercased(), a == b { return true }
        let name = entry.name.lowercased(), stem = base.lowercased()
        if name == stem { return true }
        guard name.hasPrefix(stem + "_") else { return false }
        let suffix = name.dropFirst(stem.count + 1)
        return !suffix.isEmpty && suffix.allSatisfy(\.isNumber)
    }

    public var newCount: Int { items.filter { $0.status == .new }.count }
    public var duplicates: [Item] { items.filter { if case .duplicate = $0.status { true } else { false } } }
    public var conflicts: [Item] { items.filter { if case .conflict = $0.status { true } else { false } } }

    /// Records that will carry a one-time code when imported with `policy`.
    public func withCodeCount(policy: ConflictPolicy) -> Int {
        drafts(policy: policy, access: .ask).filter { $0.oneTimeCode != nil }.count
    }

    /// The vault drafts to add: new records, plus conflicts as the policy says.
    public func drafts(policy: ConflictPolicy, access: VaultEntry.AgentAccess, source: String = "Keeper") -> [VaultDraft] {
        var taken = existingNames
        for item in items where item.status == .new { taken.insert(item.name.lowercased()) }
        var replaced = Set<String>()
        var drafts: [VaultDraft] = []
        for item in items {
            var name = item.name
            var replacing: String?
            switch item.status {
            case .duplicate: continue
            case .new: break
            case .conflict(let existingID, let existingName):
                switch policy {
                case .skip: continue
                case .replace where replaced.insert(existingID).inserted:
                    name = existingName
                    replacing = existingID
                case .replace, .keepBoth:
                    name = CredentialVault.usableName(from: item.record.title, taken: taken, fallback: "KEEPER_RECORD")
                    taken.insert(name.lowercased())
                }
            }
            let r = item.record
            let kind: VaultEntry.Kind = r.password.isEmpty ? .other : .password
            var description = "Imported from \(source)"
            if r.title != name { description = "\(r.title) — imported from \(source)" }
            drafts.append(VaultDraft(name: name, value: r.password, kind: kind, description: description,
                                     tags: [source.lowercased()], username: r.username, url: r.url, folder: r.folder,
                                     notes: r.notes, oneTimeCode: r.oneTimeCode, access: access, replacing: replacing))
        }
        return drafts
    }
}
