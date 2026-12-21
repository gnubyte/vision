import Foundation

// MARK: - Knowledge packs (`knowledge-pack/1`)
//
// What the user wants their private models to know and do, kept as plain files in ~/KnowledgePacks/<pack>/ —
// shared with Periscope, which tests models against a pack and compiles it into their weights where that pays
// (github.com/gnubyte/periscope, docs/knowledge-packs.md). Vision is where the user notices what worked: an answer
// they mark right becomes a behaviour, a fact they (or the chat's model, acting as teacher) state becomes a fact.
// Every chat can read the packs back right away (retrieval: the "Known facts" block), before any training.
//
// Records are kept as JSON dictionaries, not Codable structs, so fields Periscope (or the user) added round-trip
// untouched. Writes replace a file atomically and bump pack.json's version, as Periscope's `Pack.touch` does.

public enum KnowledgePackError: LocalizedError, Equatable {
    case notAPack(String)
    case noSuchPack(String)
    case invalid(String)

    public var errorDescription: String? {
        switch self {
        case .notAPack(let p): "Not a knowledge pack (no pack.json): \(p)"
        case .noSuchPack(let k): "There's no knowledge pack named “\(k)”."
        case .invalid(let why): why
        }
    }
}

public final class KnowledgePack: @unchecked Sendable {
    public static let format = "knowledge-pack/1"
    public let url: URL
    public private(set) var meta: [String: Any]
    private let lock = NSLock()

    public init(url: URL) throws {
        self.url = url
        let metaURL = url.appendingPathComponent("pack.json")
        guard let data = try? Data(contentsOf: metaURL),
              let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (meta["format"] as? String)?.hasPrefix("knowledge-pack/") == true else {
            throw KnowledgePackError.notAPack(url.path)
        }
        self.meta = meta
    }

    public var id: String { meta["id"] as? String ?? url.lastPathComponent }
    public var name: String { meta["name"] as? String ?? url.lastPathComponent }
    public var slug: String { meta["slug"] as? String ?? url.lastPathComponent }
    public var version: Int { meta["version"] as? Int ?? 1 }
    public var packDescription: String { meta["description"] as? String ?? "" }

    // MARK: Reading

    public func allFacts() -> [[String: Any]] { KnowledgePacks.readJSONL(url.appendingPathComponent("facts.jsonl")) }
    public func allBehaviours() -> [[String: Any]] { KnowledgePacks.readJSONL(url.appendingPathComponent("behaviours.jsonl")) }

    /// Confirmed facts valid today and not superseded — what chats and tests use.
    public func facts(status: String? = "confirmed", on day: Date = Date()) -> [[String: Any]] {
        let all = allFacts()
        let superseded = Set(all.filter { $0["status"] as? String == "confirmed" }
            .flatMap { ($0["supersedes"] as? [String]) ?? [] })
        let today = KnowledgePacks.day(day)
        return all.filter { f in
            if let status, f["status"] as? String != status { return false }
            if let id = f["id"] as? String, superseded.contains(id) { return false }
            if let from = f["valid_from"] as? String, String(from.prefix(10)) > today { return false }
            if let to = f["valid_to"] as? String, String(to.prefix(10)) < today { return false }
            return true
        }
    }

    public func behaviours(status: String? = "confirmed") -> [[String: Any]] {
        allBehaviours().filter { status == nil || $0["status"] as? String == status }
    }

    public struct Summary: Equatable, Sendable {
        public var id, slug, name, path: String
        public var version: Int
        public var confirmedFacts, proposedFacts, behaviours, scorecards: Int
    }

    public func summary() -> Summary {
        let facts = allFacts()
        let cards = (try? FileManager.default.contentsOfDirectory(atPath: url.appendingPathComponent("scorecards").path))?
            .filter { $0.hasSuffix(".json") }.count ?? 0
        return Summary(id: id, slug: slug, name: name, path: url.path, version: version,
                       confirmedFacts: facts.filter { $0["status"] as? String == "confirmed" }.count,
                       proposedFacts: facts.filter { $0["status"] as? String == "proposed" }.count,
                       behaviours: allBehaviours().filter { $0["status"] as? String != "rejected" }.count,
                       scorecards: cards)
    }

    // MARK: Writing

    /// Add facts. One with the same subject/relation/object as a fact already there isn't added again (the existing
    /// record comes back instead). `by` "user" confirms them; anyone else (the teacher model, an extractor) proposes.
    @discardableResult
    public func addFacts(_ facts: [[String: Any]], by: String = "user", now: Date = Date()) throws -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        var existing = allFacts()
        var byKey: [String: [String: Any]] = [:]
        for f in existing where !KnowledgePacks.factKey(f).isEmpty { byKey[KnowledgePacks.factKey(f)] = f }
        var out: [[String: Any]] = []
        var added = 0
        for raw in facts {
            let rec = try KnowledgePacks.normalizeFact(raw, by: by, now: now)
            let key = KnowledgePacks.factKey(rec)
            if !key.isEmpty, let same = byKey[key] {
                out.append(same)
                continue
            }
            existing.append(rec)
            if !key.isEmpty { byKey[key] = rec }
            out.append(rec)
            added += 1
        }
        if added > 0 {
            try KnowledgePacks.writeJSONL(existing, to: url.appendingPathComponent("facts.jsonl"))
            try touch(by: by, what: "added \(added) fact\(added == 1 ? "" : "s")", now: now)
        }
        return out
    }

    /// Add behaviours (an accepted answer to a conversation, optionally with the answer it replaced). The same
    /// conversation with the same answer isn't added twice.
    @discardableResult
    public func addBehaviours(_ items: [[String: Any]], by: String = "vision", now: Date = Date()) throws -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        var existing = allBehaviours()
        var seen = Set(existing.map(KnowledgePacks.behaviourKey))
        var out: [[String: Any]] = []
        for raw in items {
            let rec = try KnowledgePacks.normalizeBehaviour(raw, by: by, now: now)
            guard seen.insert(KnowledgePacks.behaviourKey(rec)).inserted else { continue }
            existing.append(rec)
            out.append(rec)
        }
        if !out.isEmpty {
            try KnowledgePacks.writeJSONL(existing, to: url.appendingPathComponent("behaviours.jsonl"))
            try touch(by: by, what: "added \(out.count) behaviour\(out.count == 1 ? "" : "s")", now: now)
        }
        return out
    }

    /// Set facts' status (confirm, reject, or back to proposed). Returns how many changed.
    @discardableResult
    public func setStatus(_ status: String, facts ids: [String], by: String = "user", now: Date = Date()) throws -> Int {
        guard ["proposed", "confirmed", "rejected"].contains(status) else { throw KnowledgePackError.invalid("Unknown status \(status)") }
        lock.lock(); defer { lock.unlock() }
        var all = allFacts()
        var changed = 0
        for i in all.indices {
            if let id = all[i]["id"] as? String, ids.contains(id), all[i]["status"] as? String != status {
                all[i]["status"] = status
                changed += 1
            }
        }
        if changed > 0 {
            try KnowledgePacks.writeJSONL(all, to: url.appendingPathComponent("facts.jsonl"))
            try touch(by: by, what: "\(status) \(changed) fact\(changed == 1 ? "" : "s")", now: now)
        }
        return changed
    }

    private func touch(by: String, what: String, now: Date) throws {
        let stamp = KnowledgePacks.iso(now)
        meta["version"] = version + 1
        meta["updated"] = stamp
        var history = meta["history"] as? [[String: Any]] ?? []
        history.append(["at": stamp, "by": by, "what": what])
        meta["history"] = Array(history.suffix(200))
        let data = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try KnowledgePacks.atomicWrite(data + Data("\n".utf8), to: url.appendingPathComponent("pack.json"))
    }
}

public enum KnowledgePacks {
    /// `~/KnowledgePacks`, or the folders in `KNOWLEDGE_PACKS` (separated by `:`), as Periscope reads them.
    public static func defaultRoots(environment: [String: String] = ProcessInfo.processInfo.environment) -> [URL] {
        if let env = environment["KNOWLEDGE_PACKS"], !env.isEmpty {
            return env.split(separator: ":").map { URL(fileURLWithPath: (String($0) as NSString).expandingTildeInPath, isDirectory: true) }
        }
        return [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("KnowledgePacks", isDirectory: true)]
    }

    /// Every pack under `roots`, by folder name.
    public static func list(roots: [URL]) -> [KnowledgePack] {
        var seen = Set<String>()
        var out: [KnowledgePack] = []
        for root in roots {
            let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for dir in dirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard let pack = try? KnowledgePack(url: dir), seen.insert(pack.id).inserted else { continue }
                out.append(pack)
            }
        }
        return out
    }

    /// A pack by id, slug, folder name or name (case ignored).
    public static func find(_ key: String, roots: [URL]) -> KnowledgePack? {
        let k = key.trimmingCharacters(in: .whitespaces).lowercased()
        let all = list(roots: roots)
        return all.first { [$0.id, $0.slug, $0.url.lastPathComponent].map { $0.lowercased() }.contains(k) }
            ?? all.first { $0.name.lowercased() == k }
    }

    /// Make a pack in the first root.
    public static func create(name: String, description: String = "", roots: [URL], by: String = "vision",
                              now: Date = Date()) throws -> KnowledgePack {
        guard let root = roots.first else { throw KnowledgePackError.invalid("No folder for knowledge packs") }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let base = slugify(name)
        var dir = root.appendingPathComponent(base, isDirectory: true)
        var n = 2
        while FileManager.default.fileExists(atPath: dir.path) {
            dir = root.appendingPathComponent("\(base)-\(n)", isDirectory: true)
            n += 1
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = iso(now)
        let meta: [String: Any] = ["format": KnowledgePack.format, "id": String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(10)),
                                   "slug": dir.lastPathComponent, "name": name, "description": description,
                                   "created": stamp, "updated": stamp, "version": 1, "languages": ["en"],
                                   "license": "private", "history": [["at": stamp, "by": by, "what": "created"]]]
        let data = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try atomicWrite(data + Data("\n".utf8), to: dir.appendingPathComponent("pack.json"))
        for file in ["facts.jsonl", "behaviours.jsonl"] {
            FileManager.default.createFile(atPath: dir.appendingPathComponent(file).path, contents: Data())
        }
        return try KnowledgePack(url: dir)
    }

    // MARK: Records

    public static func normalizeFact(_ raw: [String: Any], by: String, now: Date) throws -> [String: Any] {
        var f = raw
        let s = { (k: String) in (f[k] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        if s("statement").isEmpty {
            guard !s("subject").isEmpty, !s("relation").isEmpty, !s("object").isEmpty else {
                throw KnowledgePackError.invalid("A fact needs a statement, or a subject, relation and object")
            }
            f["statement"] = "\(s("subject")) \(s("relation")) \(s("object"))."
        }
        for k in ["subject", "relation", "object"] where f[k] == nil { f[k] = "" }
        let confirmedBy = ["user", "me"].contains(by)
        if f["id"] == nil { f["id"] = "f-" + shortID() }
        if f["aliases"] == nil { f["aliases"] = [String]() }
        if f["kind"] == nil { f["kind"] = "new" }
        guard ["new", "update", "terminology"].contains(f["kind"] as? String ?? "") else {
            throw KnowledgePackError.invalid("A fact's kind is new, update or terminology")
        }
        if f["source"] == nil { f["source"] = ["kind": "note"] }
        for k in ["valid_from", "valid_to"] where f[k] == nil { f[k] = NSNull() }
        if f["supersedes"] == nil { f["supersedes"] = [String]() }
        if f["confidence"] == nil { f["confidence"] = confirmedBy ? 1.0 : 0.8 }
        if f["status"] == nil { f["status"] = confirmedBy ? "confirmed" : "proposed" }
        guard ["proposed", "confirmed", "rejected"].contains(f["status"] as? String ?? "") else {
            throw KnowledgePackError.invalid("A fact's status is proposed, confirmed or rejected")
        }
        if f["added_by"] == nil { f["added_by"] = by }
        if f["created"] == nil { f["created"] = iso(now) }
        if f["tags"] == nil { f["tags"] = [String]() }
        return f
    }

    public static func normalizeBehaviour(_ raw: [String: Any], by: String, now: Date) throws -> [String: Any] {
        var b = raw
        guard let accepted = b["accepted"] as? String, !accepted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw KnowledgePackError.invalid("A behaviour needs an accepted answer")
        }
        let turns = (b["turns"] as? [[Any]] ?? []).compactMap { pair -> [String]? in
            guard pair.count == 2 else { return nil }
            return ["\(pair[0])", "\(pair[1])"]
        }
        guard !turns.isEmpty else { throw KnowledgePackError.invalid("A behaviour needs the conversation before the answer") }
        b["turns"] = turns
        if b["id"] == nil { b["id"] = "b-" + shortID() }
        for k in ["system", "rejected", "feedback"] where b[k] == nil { b[k] = NSNull() }
        if b["weight"] == nil { b["weight"] = 1.0 }
        if b["source"] == nil { b["source"] = ["kind": "note"] }
        if b["status"] == nil { b["status"] = ["user", "me", "vision"].contains(by) ? "confirmed" : "proposed" }
        if b["added_by"] == nil { b["added_by"] = by }
        if b["created"] == nil { b["created"] = iso(now) }
        if b["tags"] == nil { b["tags"] = [String]() }
        return b
    }

    /// What makes two facts the same fact (as Periscope's `fact_key`): subject, relation and object, normalised, when
    /// all three are there; otherwise the normalised statement ("s:…"); "" when a fact has neither.
    public static func factKey(_ f: [String: Any]) -> String {
        let parts = ["subject", "relation", "object"].map { norm(f[$0] as? String ?? "") }
        if parts.allSatisfy({ !$0.isEmpty }) { return parts.joined(separator: "|") }
        let statement = norm(f["statement"] as? String ?? "")
        return statement.isEmpty ? "" : "s:" + statement
    }

    static func behaviourKey(_ b: [String: Any]) -> String {
        let turns = (b["turns"] as? [[String]] ?? []).map { $0.joined(separator: "\u{1}") }.joined(separator: "\u{2}")
        return turns + "\u{3}" + norm(b["accepted"] as? String ?? "")
    }

    static func norm(_ s: String) -> String {
        s.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    public static func slugify(_ name: String) -> String {
        let lowered = name.lowercased()
        var out = ""
        var dash = false
        for ch in lowered {
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                out.append(ch)
                dash = false
            } else if !dash, !out.isEmpty {
                out.append("-")
                dash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "pack" : String(out.prefix(60))
    }

    static func shortID() -> String { String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(10)) }

    static func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    static func day(_ date: Date) -> String { String(iso(date).prefix(10)) }

    // MARK: Files

    public static func readJSONL(_ url: URL) -> [[String: Any]] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            return (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any]
        }
    }

    static func writeJSONL(_ records: [[String: Any]], to url: URL) throws {
        var data = Data()
        for r in records {
            data += try JSONSerialization.data(withJSONObject: r, options: [.sortedKeys, .withoutEscapingSlashes])
            data += Data("\n".utf8)
        }
        try atomicWrite(data, to: url)
    }

    static func atomicWrite(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

// MARK: - Retrieval (mirrors Periscope's packs/retrieval.py exactly: same words, scores and block)

/// BM25 over a pack's facts (statement, subject, aliases and object together), plus a boost when the question names
/// a fact's subject or an alias as a run of words: 0.5 × the summed idf of the best such name. Identical to
/// Periscope's `FactIndex`, so a chat and Periscope's "retrieval" scorecard condition show a model the same facts.
public struct KnowledgeIndex: Sendable {
    struct Doc: Sendable {
        let statement: String
        let source: String
        let terms: [String: Int]
        let length: Int
        let names: [[String]]
    }
    let docs: [Doc]
    let idf: [String: Double]
    let avgLength: Double
    let k1 = 1.5, b = 0.75, boost = 0.5

    static let stopwords: Set<String> = ["a", "an", "and", "are", "as", "at", "be", "by", "can", "do", "does", "for", "from", "how", "i", "in", "is", "it", "its", "of", "on", "or", "s", "t", "that", "the", "this", "to", "was", "were", "what", "when", "where", "which", "who", "why", "will", "with", "you", "your"]

    /// NFKC, lowercase, runs of letters and digits ("_" and punctuation split words), stopwords dropped.
    public static func tokens(_ text: String) -> [String] {
        text.precomposedStringWithCompatibilityMapping.lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
            .filter { !stopwords.contains($0) }
    }

    public init(facts: [[String: Any]]) {
        var docs: [Doc] = []
        var df: [String: Int] = [:]
        for f in facts {
            let statement = f["statement"] as? String ?? ""
            let aliases: [String] = (f["aliases"] as? [String]) ?? ((f["aliases"] as? String).map { [$0] } ?? [])
            let subject = f["subject"] as? String ?? ""
            let text = ([statement, subject] + aliases + [f["object"] as? String ?? ""]).filter { !$0.isEmpty }.joined(separator: " ")
            let toks = Self.tokens(text)
            var tf: [String: Int] = [:]
            toks.forEach { tf[$0, default: 0] += 1 }
            Set(toks).forEach { df[$0, default: 0] += 1 }
            let names = ([subject] + aliases).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .map(Self.tokens).filter { !$0.isEmpty }
            docs.append(Doc(statement: statement.split(whereSeparator: \.isWhitespace).joined(separator: " "),
                            source: Self.cite(f["source"] as? [String: Any]), terms: tf, length: toks.count, names: names))
        }
        let n = Double(docs.count)
        self.docs = docs
        self.idf = df.mapValues { log(1 + (n - Double($0) + 0.5) / (Double($0) + 0.5)) }
        self.avgLength = docs.isEmpty ? 0 : Double(docs.map(\.length).reduce(0, +)) / n
    }

    /// "[ref p.12]", "[ref]" or "" — where a fact came from (page 0 counts as a page).
    static func cite(_ source: [String: Any]?) -> String {
        guard let source else { return "" }
        let ref = ((source["ref"] as? String) ?? (source["ref"].map { "\($0)" } ?? ""))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !ref.isEmpty else { return "" }
        if let page = source["page"], !(page is NSNull) {
            let p = "\(page)".trimmingCharacters(in: .whitespaces)
            if !p.isEmpty { return "[\(ref) p.\(p)]" }
        }
        return "[\(ref)]"
    }

    static func containsRun(_ haystack: [String], _ needle: [String]) -> Bool {
        guard !needle.isEmpty, needle.count <= haystack.count else { return false }
        return (0...(haystack.count - needle.count)).contains { Array(haystack[$0..<($0 + needle.count)]) == needle }
    }

    func score(_ q: [String], _ d: Doc) -> Double {
        let norm = k1 * (1 - b + b * (avgLength > 0 ? Double(d.length) / avgLength : 0))
        var s = 0.0
        var seen = Set<String>()
        for t in q where seen.insert(t).inserted {
            guard let tf = d.terms[t], tf > 0 else { continue }
            s += (idf[t] ?? 0) * Double(tf) * (k1 + 1) / (Double(tf) + norm)
        }
        if boost > 0, s > 0 {
            var best = 0.0
            for name in d.names where Self.containsRun(q, name) {
                var sum = 0.0
                for word in name { sum += idf[word] ?? 0 }
                best = max(best, sum)
            }
            s += boost * best
        }
        return s
    }

    /// The best-matching facts: (score, statement, citation), best first; ties keep the facts' order.
    public func search(_ query: String, k: Int = 5, minScore: Double = 0.0) -> [(score: Double, statement: String, source: String)] {
        let q = Self.tokens(query)
        guard k > 0, !q.isEmpty, !docs.isEmpty else { return [] }
        var scored: [(score: Double, index: Int)] = []
        for i in docs.indices {
            let s = score(q, docs[i])
            if s > minScore { scored.append((score: s, index: i)) }
        }
        scored.sort { a, b in a.score != b.score ? a.score > b.score : a.index < b.index }
        var out: [(score: Double, statement: String, source: String)] = []
        for hit in scored.prefix(k) {
            out.append((score: hit.score, statement: docs[hit.index].statement, source: docs[hit.index].source))
        }
        return out
    }

    /// The block put in front of a question — exactly Periscope's `facts_block`:
    /// "Known facts (pack <name>):" (or "Known facts:" with no name), then "- <statement> [<ref> p.<page>]" per fact,
    /// best first, joined with "\n", no trailing newline; "" when nothing matches.
    public func factsBlock(_ query: String, k: Int = 6, packName: String?) -> String {
        // Facts with an empty statement are passed over and the next best takes their place (Periscope's top_facts).
        let hits = Array(search(query, k: docs.count).filter { !$0.statement.isEmpty }.prefix(k))
        guard !hits.isEmpty else { return "" }
        let name = (packName ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let header = name.isEmpty ? "Known facts:" : "Known facts (pack \(name)):"
        return ([header] + hits.map { "- \($0.statement)" + ($0.source.isEmpty ? "" : " \($0.source)") }).joined(separator: "\n")
    }
}
