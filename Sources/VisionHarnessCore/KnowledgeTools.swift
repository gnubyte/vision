import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Knowledge pack tools
//
// The chat's model — often a big hosted one, acting as the teacher — reads and grows the user's knowledge packs
// (see `KnowledgePacks`), and drives Periscope, which tests and compiles them into the user's private models.

/// Search the packs, or list them.
public struct KnowledgeSearchTool: ToolExecutor {
    public static let name = "knowledge_search"
    public static let spec = ToolSpec(
        name: name,
        description: "Search the user's knowledge packs (~/KnowledgePacks): what they want their private models to know (facts) and how they want them to answer (behaviours). An empty query lists the packs with their counts. Returns fact ids, so you can tell the user which to confirm.",
        parameters: #"{"type":"object","properties":{"query":{"type":"string","description":"Words to match. Empty lists the packs."},"pack":{"type":"string","description":"Only this pack (name or slug)."},"status":{"type":"string","enum":["confirmed","proposed","all"],"description":"Which facts (default confirmed)."}}}"#
    )

    public let roots: [URL]
    public init(roots: [URL]) { self.roots = roots }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let query = (Self.string(args, "query") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let status = Self.string(args, "status") ?? "confirmed"
        var packs = KnowledgePacks.list(roots: roots)
        if let key = Self.string(args, "pack"), !key.isEmpty {
            guard let one = KnowledgePacks.find(key, roots: roots) else {
                return ToolResult(output: "Error: no knowledge pack named “\(key)”. Packs: \(packs.map(\.name).joined(separator: ", ")).")
            }
            packs = [one]
        }
        guard !packs.isEmpty else {
            return ToolResult(output: "There are no knowledge packs yet (\(roots.first?.path ?? "~/KnowledgePacks")). knowledge_add creates one.")
        }
        if query.isEmpty {
            let lines = packs.map { p -> String in
                let s = p.summary()
                return "- \(s.name) (\(s.slug)): \(s.confirmedFacts) confirmed facts, \(s.proposedFacts) proposed, \(s.behaviours) behaviours, v\(s.version)\(s.scorecards > 0 ? ", \(s.scorecards) scorecards" : "")"
                    + (p.packDescription.isEmpty ? "" : " — \(p.packDescription)")
            }
            return ToolResult(output: "\(packs.count) knowledge pack\(packs.count == 1 ? "" : "s"):\n" + lines.joined(separator: "\n"))
        }
        var lines: [String] = []
        for pack in packs {
            let facts = pack.facts(status: status == "all" ? nil : status)
            let index = KnowledgeIndex(facts: facts)
            let hits = index.search(query, k: 8)
            for hit in hits {
                let fact = facts.first { $0["statement"] as? String == hit.statement }
                let id = fact?["id"] as? String ?? "?"
                let st = fact?["status"] as? String ?? ""
                lines.append("- [\(pack.slug) \(id) \(st)] \(hit.statement)" + (hit.source.isEmpty ? "" : " \(hit.source)"))
            }
        }
        return ToolResult(output: lines.isEmpty ? "Nothing in the packs matches “\(query)”." : lines.joined(separator: "\n"))
    }
}

/// Add facts or a behaviour to a pack.
public struct KnowledgeAddTool: ToolExecutor {
    public static let name = "knowledge_add"
    public static let spec = ToolSpec(
        name: name,
        description: """
        Add to one of the user's knowledge packs, so their private models learn it (Periscope tests and compiles packs into model weights; chats read them back at once). Use it when the user asks you to remember something for their models, to teach their models what worked, or to turn a document or this conversation into knowledge. Facts must be atomic, true and self-contained (one claim, positive wording, names spelled exactly as used). A behaviour is a question with the answer the user accepted (and, optionally, the answer they rejected and why). Set confirmed=true only when the user has explicitly stated or approved the item in this conversation; otherwise items are proposed and the user confirms them later (Knowledge Packs sheet, or knowledge_search with status proposed). The pack is created if it doesn't exist.
        """,
        parameters: #"""
        {"type":"object","properties":{
          "pack":{"type":"string","description":"Pack name or slug. Default: the user's default pack."},
          "facts":{"type":"array","items":{"type":"object","properties":{
            "statement":{"type":"string"},"subject":{"type":"string"},"relation":{"type":"string"},"object":{"type":"string"},
            "aliases":{"type":"array","items":{"type":"string"}},"kind":{"type":"string","enum":["new","update","terminology"]},
            "quote":{"type":"string","description":"Verbatim text this came from, if any."}},"required":["statement"]}},
          "behaviour":{"type":"object","properties":{
            "question":{"type":"string"},"accepted":{"type":"string"},"rejected":{"type":"string"},"feedback":{"type":"string"}},
            "required":["question","accepted"]},
          "confirmed":{"type":"boolean","description":"Only true when the user explicitly stated or approved these items."}}}
        """#
    )

    public let roots: [URL]
    public let defaultPack: String
    public let chatID: String?
    public let model: String?
    public let onChange: @Sendable () -> Void

    public init(roots: [URL], defaultPack: String, chatID: String?, model: String?, onChange: @escaping @Sendable () -> Void = {}) {
        self.roots = roots
        self.defaultPack = defaultPack
        self.chatID = chatID
        self.model = model
        self.onChange = onChange
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let dict = JSONArgs.dictionary(args)
        let key = (dict["pack"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? defaultPack
        let confirmed = dict["confirmed"] as? Bool ?? false
        let by = confirmed ? "user" : "teacher"
        do {
            let pack = try KnowledgePacks.find(key, roots: roots) ?? KnowledgePacks.create(name: key, roots: roots, by: "vision")
            var source: [String: Any] = ["kind": "chat"]
            if let chatID { source["ref"] = chatID }
            if let model { source["model"] = model }
            var report: [String] = []
            if let facts = dict["facts"] as? [[String: Any]], !facts.isEmpty {
                let records = facts.map { f -> [String: Any] in
                    var r = f
                    var src = source
                    if let quote = f["quote"] as? String, !quote.isEmpty { src["span"] = quote }
                    r.removeValue(forKey: "quote")
                    r["source"] = src
                    return r
                }
                let stored = try pack.addFacts(records, by: by)
                report.append("\(stored.count) fact\(stored.count == 1 ? "" : "s") in “\(pack.name)” (\(confirmed ? "confirmed" : "proposed — the user confirms them")): "
                              + stored.map { "\($0["id"] as? String ?? "?")" }.joined(separator: ", "))
            }
            if let b = dict["behaviour"] as? [String: Any], let q = b["question"] as? String, let a = b["accepted"] as? String {
                var rec: [String: Any] = ["turns": [["user", q]], "accepted": a, "source": source]
                if let r = b["rejected"] as? String, !r.isEmpty { rec["rejected"] = r }
                if let fb = b["feedback"] as? String, !fb.isEmpty { rec["feedback"] = fb }
                rec["status"] = confirmed ? "confirmed" : "proposed"
                let stored = try pack.addBehaviours([rec], by: confirmed ? "vision" : "teacher")
                report.append(stored.isEmpty ? "That behaviour is already in “\(pack.name)”." : "1 behaviour added to “\(pack.name)” (\(stored[0]["id"] as? String ?? "?")).")
            }
            guard !report.isEmpty else { return ToolResult(output: "Error: give facts or a behaviour to add.") }
            onChange()
            return ToolResult(output: report.joined(separator: "\n") + "\nPack folder: \(pack.url.path)")
        } catch {
            return ToolResult(output: "Error: \(error.localizedDescription)")
        }
    }
}

// MARK: - Periscope

/// Where a running Periscope engine says it listens (`~/.periscope/engine.json`, written at engine start).
public enum PeriscopeEngine {
    public struct Info: Equatable, Sendable {
        public var port: Int
        public var pid: Int32
        public var dataDir: String?
    }

    public static func discoveryFile(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let custom = environment["PERISCOPE_DISCOVERY"], !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".periscope/engine.json")
    }

    /// The engine's port, when the file is there and its process is alive.
    public static func discover(file: URL = discoveryFile()) -> Info? {
        guard let data = try? Data(contentsOf: file),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let port = obj["port"] as? Int, port > 0, port < 65536 else { return nil }
        let pid = Int32(obj["pid"] as? Int ?? 0)
        if pid > 0, kill(pid, 0) != 0, errno == ESRCH { return nil }   // a stale file from a stopped engine
        return Info(port: port, pid: pid, dataDir: obj["data_dir"] as? String)
    }

    /// Calls that change a model's weights or write a model: they ask first outside full access.
    static func changesWeights(method: String, path: String, body: [String: Any]?) -> Bool {
        guard method == "POST" else { return false }
        if ["/edits", "/export", "/transplant/build"].contains(path) { return true }
        if path.hasPrefix("/packs/"), path.hasSuffix("/promote") { return true }
        if path.hasPrefix("/strands/"), path.hasSuffix("/apply") { return (body?["mode"] as? String) == "merge" }
        // A variant build trains, merges and writes a new GGUF; a rebuild does it on a new base model.
        if path == "/variants/build" { return true }
        if path.hasPrefix("/variants/"), path.hasSuffix("/rebuild") { return true }
        return false
    }

    /// A yes/no field of a request body, read on the safe side of how Periscope reads it. Periscope's `_flag` takes
    /// true, 1, "true", "yes", "on" and "1" as yes (models often send scalars as text), so a check that only saw a
    /// JSON true would let `"allow_hosted": "true"` through without a question. Here anything that isn't plainly no
    /// counts as yes: only false, 0, "false", "no", "off", "0" (any case, spaces trimmed), null (Periscope reads it
    /// as left out) and a missing key are no.
    static func saysYes(_ value: Any?) -> Bool {
        guard let value, !(value is NSNull) else { return false }
        if let text = value as? String {
            let word = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !["false", "no", "off", "0"].contains(word)
        }
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.doubleValue != 0 }
        if let number = value as? Int { return number != 0 }
        if let number = value as? Double { return number != 0 }
        return true   // a list or an object: not a plain no
    }

    /// Book pages leaving this machine: an import that lets a hosted (non-local) reader see them.
    static func sendsBookPagesOut(method: String, path: String, body: [String: Any]?) -> Bool {
        guard method == "POST", path.hasPrefix("/packs/"), path.hasSuffix("/import/book") else { return false }
        return saysYes(body?["allow_hosted"])
    }

    /// The path as the engine routes it: query dropped, percent-escapes decoded (the engine's router matches the
    /// decoded path), empty segments and a trailing slash removed (the engine redirects "/x/" to "/x"). Every check
    /// here runs on this form, so "/lora/cloud/submit/" or "/lora/cloud/%73ubmit" can't slip past the question.
    static func routePath(_ path: String) -> String {
        var p = path
        if let cut = p.firstIndex(where: { $0 == "?" || $0 == "#" }) { p = String(p[..<cut]) }
        p = p.removingPercentEncoding ?? p
        return "/" + p.split(separator: "/").joined(separator: "/")
    }

    /// The user's data leaving this machine through one call, and what to ask before it goes.
    struct DataLeaving: Equatable, Sendable {
        /// Who receives it: "Together AI", "the machine at gpu.example.com (over SSH)", "a hosted reader model".
        var destination: String
        /// The question put to the user.
        var question: String
        /// What the tool answers when the user says no.
        var declined: String
        /// Cloud training only: a second, separate question when the call also agrees to send text from books the
        /// user owns (consent.private_data_ok), as Periscope's CLI wants --allow-private-data on top of the upload yes.
        var bookTextQuestion: String?
        var bookTextDeclined: String?
    }

    /// Calls that send the user's data to someone else: book pages read by a hosted (non-local) reader; text from
    /// books the user owns going to a model outside their machines through any other call that says allow_hosted (a
    /// score, a benchmark, a LoRA eval: for a pack built from books, Periscope answers 403 to those against a model
    /// outside the user's machines unless allow_hosted is set); and a LoRA recipe's training data uploaded to a cloud
    /// training provider (POST /lora/cloud/submit, which the tool also checks against Periscope's own plan before
    /// asking: see `cloudConsentProblem`). allow_hosted counts as set the way Periscope reads it, text included
    /// (`saysYes`). Nil when nothing leaves. Periscope enforces its own consent too; this question is the user's yes,
    /// so the model can't give it for them. Outside full access, that is: under full access every question is
    /// answered yes without reaching the user (`PermissionPolicy.gate`), so there the chat is the only place they say
    /// yes, and the tool's description says so.
    static func sendsDataOffMachine(method: String, path: String, body: [String: Any]?) -> DataLeaving? {
        let route = routePath(path)
        if sendsBookPagesOut(method: method, path: route, body: body) {
            return DataLeaving(destination: "a hosted reader model",
                               question: "Periscope: \(route) — pages of your book will be sent to a hosted (non-local) reader model.",
                               declined: "Error: the user declined sending book pages to a hosted reader. Import with the local reader (leave allow_hosted out) instead.")
        }
        if method == "POST", route == "/lora/cloud/submit" { return cloudSubmission(body) }
        if method == "POST", saysYes(body?["allow_hosted"]) {
            let hosts = urlHosts(in: body ?? [:])
            let named = hosts.isEmpty ? "" : " (this call names \(hosts.joined(separator: ", ")))"
            return DataLeaving(destination: hosts.isEmpty ? "a hosted model" : hosts.joined(separator: ", "),
                               question: "Periscope: POST \(route) — allow_hosted: text from books you own (facts, test "
                                   + "questions) may go to a model outside your machines\(named).",
                               declined: "Error: the user declined sending text from their books to a hosted model. Leave "
                                   + "allow_hosted out: use a model on their own machines, or leave the book packs out.")
        }
        return nil
    }

    /// What a cloud submission (POST /lora/cloud/submit) sends, to whom, and the questions to ask. `plan` is
    /// Periscope's own answer to POST /lora/cloud/plan for the same recipe, provider and options, which the tool asks
    /// for itself before asking the user: the question quotes that plan's consent text, never the text in the model's
    /// request (Periscope doesn't check that text, and it records it as what the user agreed to), and the second
    /// question is asked when that plan says the data holds text from books the user owns, naming the books. Without
    /// a plan the question names the destination only, and the book question follows the request's private_data_ok.
    static func cloudSubmission(_ body: [String: Any]?, plan: [String: Any]? = nil) -> DataLeaving {
        let provider = cloudProvider(body)
        let destination = cloudDestination(provider, body: body)
        let consent = body?["consent"] as? [String: Any] ?? [:]
        let planned = plan?["consent"] as? [String: Any]
        var question = "Periscope: POST /lora/cloud/submit — uploads your training data"
        if let recipe = body?["recipe"] as? String, !recipe.isEmpty { question += " (recipe \(recipe))" }
        question += " to \(destination), a third party, to train a LoRA there."
        if let said = planned?["text"] as? String, !said.isEmpty {
            let limit = 1500
            let shown: String = said.count > limit
                ? String(said.prefix(limit)) + " … (\(said.count - limit) more characters: the whole sentence is in the plan)"
                : said
            question += " Periscope's plan says: “\(shown)”"
        } else {
            question += " It stays there until you run forget."
        }
        var leaving = DataLeaving(
            destination: destination, question: question,
            declined: "Error: the user declined uploading their training data to \(destination). Don't retry and "
                + "don't send it another way; ask what they'd like instead (training on their own machines uploads nothing).")
        let books = planned.map { saysYes($0["private_data"]) } ?? saysYes(consent["private_data_ok"])
        if books {
            let titles = (planned?["private_books"] as? [Any] ?? []).compactMap { $0 as? String }.filter { !$0.isEmpty }
            let which = titles.isEmpty ? "" : ": \(titles.joined(separator: "; "))"
            leaving.bookTextQuestion = "Periscope: POST /lora/cloud/submit — the training data includes text from books "
                + "you own (personal copies, for your private use)\(which). Send that text to \(destination) too? This "
                + "is a second, separate yes."
            leaving.bookTextDeclined = "Error: the user agreed to the upload but not to sending text from books they own "
                + "to \(destination). Nothing was sent. Don't set consent.private_data_ok; offer a recipe made without "
                + "the book packs, or training on their own machines."
        }
        return leaving
    }

    /// The body for POST /lora/cloud/plan that matches a submission: its recipe, provider and options, which are all
    /// Periscope's plan reads.
    static func cloudPlanBody(_ body: [String: Any]?) -> [String: Any] {
        var plan: [String: Any] = [:]
        for key in ["recipe", "provider", "options"] { if let value = body?[key] { plan[key] = value } }
        return plan
    }

    /// Why a cloud submission can't go ahead as sent, checked against Periscope's own plan for it, or nil when it
    /// can. When this answers, nothing is asked and nothing is sent. The consent must be the plan's consent block:
    /// it names this provider, carries the plan's `binding` (the exact files, where they go, the settings and the
    /// endpoint, which Periscope checks again at submit), its text (if any) is the plan's sentence, and it says
    /// uploads_ok, plus private_data_ok when the plan says the data holds text from books the user owns. A bare
    /// consent ({provider, uploads_ok}, which Periscope takes from its command line) is refused here: through this
    /// tool the user agrees to a plan they were shown.
    static func cloudConsentProblem(_ body: [String: Any], plan: [String: Any]) -> String? {
        let provider = cloudProvider(body)
        let destination = cloudDestination(provider, body: body)
        let planned = plan["consent"] as? [String: Any] ?? [:]
        let planText = planned["text"] as? String ?? ""
        let showPlan = planText.isEmpty ? "" : " Periscope's plan says: “\(planText)”"
        guard saysYes(plan["supported"]) else {
            let why = (plan["why"] as? String).map { $0.isEmpty ? "" : ": \($0)" } ?? ""
            return "Error: nothing was sent. Periscope's plan says this recipe can't be trained at \(destination)\(why)."
        }
        guard let consent = body["consent"] as? [String: Any] else {
            return "Error: nothing was sent. Send the plan's consent block back as consent: POST /lora/cloud/plan with "
                + "the same recipe, provider and options, show the user its consent.text word for word, and once they "
                + "say yes, send its consent block with uploads_ok: true." + showPlan
        }
        guard consent["binding"] is [String: Any] else {
            return "Error: nothing was sent. The consent isn't the plan's consent block: it has no binding (what ties it "
                + "to the exact files, destination and settings the user was shown). POST /lora/cloud/plan with the same "
                + "recipe, provider and options, show the user its consent.text word for word, and send its consent "
                + "block back unchanged except uploads_ok and private_data_ok." + showPlan
        }
        if let named = consent["provider"] as? String, named != provider {
            return "Error: nothing was sent. The consent names “\(named)”, not “\(provider)”: consent is given to one "
                + "provider at a time. Plan with \(provider) and send that plan's consent block."
        }
        if let said = consent["text"] as? String, !said.isEmpty, withoutStamps(said) != withoutStamps(planText) {
            return "Error: nothing was sent. The consent's text isn't the sentence in Periscope's plan. Show the user "
                + "the plan's consent.text word for word and send its consent block back unchanged except uploads_ok "
                + "and private_data_ok." + showPlan
        }
        guard saysYes(consent["uploads_ok"]) else {
            return "Error: nothing was sent. consent.uploads_ok isn't true: set it only after the user said yes in "
                + "this chat to uploading to \(destination)." + showPlan
        }
        if saysYes(planned["private_data"]), !saysYes(consent["private_data_ok"]) {
            return "Error: nothing was sent. Periscope's plan says the training data holds text from books the user "
                + "owns. Sending it to \(destination) needs consent.private_data_ok: true, a second, separate yes "
                + "they give in this chat; otherwise offer a recipe made without the book packs, or training on "
                + "their own machines." + showPlan
        }
        return nil
    }

    /// The consent the tool sends once the user agreed: the request's consent block (its binding and file list,
    /// which Periscope checks against its own plan at submit) with the plan's sentence as its text, so the sentence
    /// Periscope records as agreed to is the one the user was shown, and the answers as plain true / false.
    static func agreedConsent(_ body: [String: Any], plan: [String: Any], bookText: Bool) -> [String: Any] {
        var consent = body["consent"] as? [String: Any] ?? [:]
        if let text = (plan["consent"] as? [String: Any])?["text"] as? String, !text.isEmpty { consent["text"] = text }
        consent["provider"] = cloudProvider(body)
        consent["uploads_ok"] = true
        consent["private_data_ok"] = bookText
        return consent
    }

    /// A consent sentence with its time stamps replaced by "<time>", for comparing the sentence the model was given
    /// with a fresh plan's: a provider that names each upload afresh (a Fireworks dataset name ends in the time, in
    /// base 36) gives every plan a new name. Periscope's own rule (cloud_train._is_stamp): a run of ASCII letters and
    /// digits that is a Unix time within 30 days of `now`, written in base 36 (6 lower-case characters) or decimal
    /// (10 digits).
    static func withoutStamps(_ text: String, now: Date = Date()) -> String {
        let seconds = now.timeIntervalSince1970
        func isStamp(_ token: String) -> Bool {
            let value: Int?
            if token.count == 6, token == token.lowercased() {
                value = Int(token, radix: 36)
            } else if token.count == 10, token.allSatisfy({ $0.isASCII && $0.isNumber }) {
                value = Int(token)
            } else {
                value = nil
            }
            guard let value else { return false }
            return abs(Double(value) - seconds) <= 30 * 86_400
        }
        var out = "", token = ""
        for ch in text {
            if ch.isASCII, ch.isLetter || ch.isNumber {
                token.append(ch)
                continue
            }
            if !token.isEmpty { out += isStamp(token) ? "<time>" : token; token = "" }
            out.append(ch)
        }
        if !token.isEmpty { out += isStamp(token) ? "<time>" : token }
        return out
    }

    /// The trained results a forget would delete at the provider, and what to ask first; nil when it deletes only
    /// the uploaded data, which forget is for. POST /lora/cloud/jobs/{id}/forget with delete_adapter (hf-jobs: the
    /// adapter repository), forget_model (fireworks: the trained model) or forget_job (fireworks: the job) deletes
    /// what the paid run made, and before fetch that run is lost. An hf-jobs job forgotten with delete_adapter left
    /// out follows the choice it was submitted with (Periscope's forget route), so that asks too; delete_adapter:
    /// false keeps the repository and asks nothing.
    static func deletesCloudResults(method: String, path: String, body: [String: Any]?) -> (question: String, declined: String)? {
        let route = routePath(path)
        let parts = route.split(separator: "/").map(String.init)
        guard method == "POST", parts.count == 5, parts[0] == "lora", parts[1] == "cloud", parts[2] == "jobs",
              parts[4] == "forget" else { return nil }
        let id = parts[3]
        var what: [String] = []
        if saysYes(body?["delete_adapter"]) { what.append("the adapter's repository (delete_adapter)") }
        if saysYes(body?["forget_model"]) { what.append("the trained model (forget_model)") }
        if saysYes(body?["forget_job"]) { what.append("the job itself (forget_job)") }
        let fetch = "POST /lora/cloud/jobs/\(id)/fetch"
        let declined = "Error: the user declined deleting the trained results at the provider. Nothing was deleted. Fetch "
            + "the adapter first, or forget with delete_adapter, forget_model and forget_job set to false, which deletes "
            + "only the uploaded data."
        if !what.isEmpty {
            return ("Periscope: POST \(route) — besides the uploaded data, this deletes at the provider what the paid "
                    + "training run made: \(what.joined(separator: ", ")). This can't be undone: fetch the adapter first "
                    + "(\(fetch)), or the run is lost.", declined)
        }
        let unset = body?["delete_adapter"] == nil || body?["delete_adapter"] is NSNull
        guard id.hasPrefix("hf-jobs-"), unset else { return nil }
        return ("Periscope: POST \(route) — deletes the uploaded data at Hugging Face, and, if this job was submitted "
                + "with delete_adapter, the trained adapter's repository too (send delete_adapter: false to keep it). If "
                + "so, fetch the adapter first (\(fetch)), or the paid run is lost: this can't be undone.", declined)
    }

    /// The hosts of the endpoints a body names (keys ending in "url", at the top level or one level down), for the
    /// question about book text going to a hosted model.
    static func urlHosts(in body: [String: Any]) -> [String] {
        var values: [String] = []
        for (key, value) in body.sorted(by: { $0.key < $1.key }) {
            if key.lowercased().hasSuffix("url"), let text = value as? String { values.append(text) }
            if let inner = value as? [String: Any] {
                for (k, v) in inner.sorted(by: { $0.key < $1.key }) where k.lowercased().hasSuffix("url") {
                    if let text = v as? String { values.append(text) }
                }
            }
        }
        var hosts: [String] = []
        for text in values where !text.isEmpty {
            let host = URLComponents(string: text)?.host ?? text
            if !hosts.contains(host) { hosts.append(host) }
        }
        return hosts
    }

    /// The provider a cloud submission names ("" when it names none).
    static func cloudProvider(_ body: [String: Any]?) -> String {
        ((body?["provider"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Who a cloud submission sends the data to, in the user's words.
    static func cloudDestination(_ provider: String, body: [String: Any]?) -> String {
        switch provider {
        case "hf-jobs": return "Hugging Face (Hugging Face Jobs)"
        case "together": return "Together AI"
        case "fireworks": return "Fireworks AI"
        case "ssh":
            // The box is named in options (the CLI's --host), or in the provider settings.
            let places = [body?["options"], body?["provider_cfg"], body?["provider_options"]].compactMap { $0 as? [String: Any] }
            let host = places.compactMap { $0["host"] as? String }.first { !$0.isEmpty } ?? "a machine the call doesn't name"
            return "the machine at \(host) (over SSH; whoever runs it can read its disks)"
        default: return "the provider “\(provider)”"
        }
    }

    /// Calls that carry credentials. The model never handles API keys, tokens or passwords: the user enters them in
    /// Periscope (`python -m periscope.packs lora cloud login PROVIDER`), so the tool refuses these outright:
    /// /lora/cloud/login (and anything under /lora/cloud named login or credentials), and any /lora/cloud body with a
    /// key named like a credential. Returns why, or nil.
    static func handlesSecrets(method: String, path: String, body: [String: Any]?) -> String? {
        let parts = routePath(path).lowercased().split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "lora", parts[1] == "cloud" else { return nil }
        if parts.contains("login") || parts.contains("credentials") || parts.contains("logout") {
            return "\(routePath(path)) takes the user's API keys"
        }
        if let body, let key = secretKey(in: body) { return "the body carries a credential (“\(key)”)" }
        return nil
    }

    /// The first dictionary key, at any depth, named like a credential (`namesCredential`).
    static func secretKey(in value: Any) -> String? {
        if let dict = value as? [String: Any] {
            for (key, inner) in dict.sorted(by: { $0.key < $1.key }) {
                if namesCredential(key) { return key }
                if let found = secretKey(in: inner) { return found }
            }
        } else if let list = value as? [Any] {
            for inner in list { if let found = secretKey(in: inner) { return found } }
        }
        return nil
    }

    /// Whether a key's name says it holds a credential, judged by its whole words (`nameWords`), not by what it
    /// contains: a word TOKEN, SECRET(S), PASSWORD(S), PASSWD, PASSPHRASE, CREDENTIAL(S), CREDS, APIKEY, AUTH or
    /// AUTHORIZATION; the words API KEY, ACCESS KEY or PRIVATE KEY in a row; or FIREWORKS_ACCOUNT_ID, which Periscope's
    /// Fireworks provider reads as a credential. So HF_TOKEN, TOGETHER_API_KEY, apiKey, client_secret and creds are
    /// credentials, and max_tokens, price_per_million_tokens (a Fireworks option) and max_context_length are not.
    static func namesCredential(_ key: String) -> Bool {
        let words = nameWords(key)
        let alone: Set<String> = ["TOKEN", "SECRET", "SECRETS", "PASSWORD", "PASSWORDS", "PASSWD", "PASSPHRASE",
                                  "CREDENTIAL", "CREDENTIALS", "CREDS", "APIKEY", "AUTH", "AUTHORIZATION"]
        if words.contains(where: alone.contains) { return true }
        let pairs: Set<String> = ["API KEY", "ACCESS KEY", "PRIVATE KEY"]
        if zip(words, words.dropFirst()).contains(where: { pairs.contains("\($0.0) \($0.1)") }) { return true }
        return words.joined(separator: "_") == "FIREWORKS_ACCOUNT_ID"
    }

    /// A key's words, upper-cased: split at anything that isn't a letter or a digit, and at camelCase humps
    /// ("hfToken" → HF, TOKEN; "APIKey" → API, KEY; "price_per_million_tokens" → PRICE, PER, MILLION, TOKENS).
    static func nameWords(_ key: String) -> [String] {
        var words: [String] = []
        var word = ""
        let chars = Array(key)
        for (i, ch) in chars.enumerated() {
            guard ch.isLetter || ch.isNumber else {
                if !word.isEmpty { words.append(word); word = "" }
                continue
            }
            if ch.isUppercase, let last = word.last {
                let nextIsLower = i + 1 < chars.count && chars[i + 1].isLowercase
                if last.isLowercase || last.isNumber || (last.isUppercase && nextIsLower) {
                    words.append(word)
                    word = ""
                }
            }
            word.append(ch)
        }
        if !word.isEmpty { words.append(word) }
        return words.map { $0.uppercased() }
    }
}

/// Call the local Periscope engine's HTTP API.
public struct PeriscopeTool: ToolExecutor {
    public static let name = "periscope"
    public static let spec = ToolSpec(
        name: name,
        description: """
        Drive Periscope, the user's local tool for opening up their private models (GGUF): test them against a knowledge pack, build tests, train and apply strands (small weight changes), freeze parts, edit weights and export a new model. Calls go to the Periscope engine on this Mac (http://127.0.0.1, found automatically). Useful calls:
        GET /status · GET /models · POST /load {name|path} · GET /structure
        GET /packs · GET /packs/{pack} · GET /packs/{pack}/facts?status=proposed · POST /packs/{pack}/facts/confirm {ids}
        POST /packs/{pack}/tests {} (job: builds held-out test questions with the teacher) · POST /packs/{pack}/score {target_url, model, conditions:["closed","retrieval"]} (job) · GET /packs/{pack}/scorecards
        POST /packs/{pack}/compile {steps} (job: trains the pack into the loaded model, then scores base vs compiled; the result has a verdict) · POST /packs/{pack}/promote {name} (job: merges it into the weights and exports a new GGUF to Ollama — only when the verdict says it helped)
        POST /packs/{pack}/import/pdf {paths:[…]} (job) · POST /packs/{pack}/import/capture {path} · GET /v1/models (the loaded model, and <model>@compiled while a strand is live)
        GET /teacher · POST /teacher {base_url, model}
        GET /strands · POST /strands/build {name, captures:[paths], sources:[ids], steps} (job) · POST /strands/{id}/try {prompt} · POST /strands/{id}/apply {mode:"live"|"off"|"merge"}
        POST /trace {prompt} · POST /project {frozen:{"L12.H3":"zero"}} (freeze parts) · POST /export {name} (writes a GGUF and registers it with Ollama)
        GET /fingerprint?path=… · GET /jobs/{id}
        Variants (the user's own version of a model file, rebuilt from packs): POST /variants/inspect {model_path} (can it be trained here: into the weights, as an adapter next to a large model, or retrieval only, and why) · POST /variants/plan {model_path, packs:[…]} · POST /variants/explain {plan} · POST /variants/build {name, model_path, packs, register} (job) · GET /variants · GET /variants/{slug} · POST /variants/{slug}/rebuild {model_path} (job: a newer base model)
        Godot as the judge: GET /godot · POST /godot/install (job) · GET /godot/tasks · POST /godot/check {code} · POST /packs/{pack}/godot/verify (job) · POST /packs/{pack}/godot/loop {task, n, generator:{base_url, model}} (job) · POST /packs/seed/godot-docs {version:"4.8-stable"} (job)
        More Godot knowledge (all jobs): POST /packs/seed/godot-manual {version, pages} (the manual's best practices) · POST /packs/seed/godot-demos {version, demos:"curated"|"all"|[names], pack} (the official demo projects) · POST /packs/seed/game-feel {confirm, with_references} ("Game feel & 3Cs") · POST /packs/{pack}/godot/references {tasks} (the suite's reference answers as confirmed behaviours) · POST /packs/{pack}/lint {write} (job: lints every script in a pack and records the findings in it unless write:false) · GET /packs/game-feel/checklist?topic=camera&format=text (a game-feel review checklist). Code checks: POST /godot/check {code, strict:"typed"|"all"} (adds Godot's warnings) · POST /godot/lint {code} (findings: line, rule, severity, message, hint)
        Godot benchmark (how good is a model at Godot, and does context fix it?): POST /godot/bench {target_url, model, tasks, n, conditions:["closed","rules","retrieval","rules+retrieval"], packs, thinking} (job: a godot-bench/1 report) · GET /godot/bench (past reports) · GET /godot/bench/{id} · GET /godot/bench/compare?a=ID&b=ID · POST /godot/run {task, code} (one task's checks on a script)
        Books the user owns: POST /packs/{pack}/import/book {paths:[…]} (job; EPUB, PDF or page photos; DRM-protected books are refused; read by a local model unless allow_hosted:true, which only the user can agree to)
        Private LoRA (training on other machines, when inspect or the plan says this Mac can't or would take too long: Qwen4 on the user's Spark on the GGUF they serve, route gguf; GLM-5.3-Flash on rented GPUs; benchmark first): POST /packs/training-export {packs, out, prefs} (job) · POST /lora/recipe {model:"qwen4"|"glm"|"auto", packs, out, base_gguf, base_hf, route} (job: a recipe folder to copy to the trainer) · GET /lora/recipes · GET /lora/recipes/{slug} · POST /lora/eval {url, model, adapter_url, adapter_model | toggle_lora:true, packs, recipe, godot, n} (job: base vs adapter, keep or not; one model at a time: save_base_report:true, then against_report:"latest"). Converting, fusing, merging and EXL3 run on the Spark (CLI only). allow_hosted in any call (true, or "true", "yes", 1: Periscope takes them all) sends text from the user's books to a model outside their machines: only they can agree. Outside full access Vision asks them; under full access nobody is asked, so get their yes in this chat first
        Cloud training (uploads the recipe's data to a provider): GET /lora/cloud/providers · GET /lora/cloud/providers/{name}?check=true (does the key work) · POST /lora/cloud/plan {recipe, provider, options} (uploads nothing; show its consent.text word for word) · POST /lora/cloud/submit {recipe, provider, options, consent} (the same options, and the plan's consent block unchanged except uploads_ok and private_data_ok. Vision plans again itself and shows the user Periscope's own consent.text; a consent without the plan's binding, or with other text, is refused. Outside full access the user is asked here, and again for book text; under full access nobody is asked, so get their yes in this chat first) · GET /lora/cloud/jobs · GET /lora/cloud/jobs/{id}?logs=200 · POST /lora/cloud/jobs/{id}/fetch (job; next_steps) · POST /lora/cloud/jobs/{id}/cancel · POST /lora/cloud/jobs/{id}/forget {delete_adapter, forget_model, forget_job} (deletes the uploads; those switches also delete what the paid run made, so fetch first: the user is asked). Keys never go through this tool: /lora/cloud/login is refused; the user saves them in Periscope
        Jobs return {id, done:false}: pass wait (seconds) to wait for them here, or poll GET /jobs/{id}. The model-workshop skill walks through all of this.
        """,
        parameters: #"{"type":"object","properties":{"method":{"type":"string","enum":["GET","POST"]},"path":{"type":"string","description":"e.g. /packs or /packs/godot-4/score"},"body":{"type":"object","description":"JSON body for POST."},"wait":{"type":"integer","description":"Seconds to wait for a job to finish (max 900)."}},"required":["method","path"]}"#
    )

    /// Sends one request to the engine (port, method, path, JSON body) and returns its status and bytes. The real
    /// one is `http`; tests pass a stand-in engine.
    typealias Transport = @Sendable (_ port: Int, _ method: String, _ path: String, _ body: Data?) async throws -> (status: Int, data: Data)

    public let discover: @Sendable () -> PeriscopeEngine.Info?
    let transport: Transport

    public init(discover: @escaping @Sendable () -> PeriscopeEngine.Info? = { PeriscopeEngine.discover() }) {
        self.init(discover: discover, transport: Self.http)
    }

    init(discover: @escaping @Sendable () -> PeriscopeEngine.Info?, transport: @escaping Transport) {
        self.discover = discover
        self.transport = transport
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let dict = JSONArgs.dictionary(args)
        let method = (dict["method"] as? String ?? "GET").uppercased()
        let path = dict["path"] as? String ?? ""
        guard method == "GET" || method == "POST" else { return ToolResult(output: "Error: method is GET or POST.") }
        guard path.hasPrefix("/"), !path.contains("://"), !path.contains("..") else {
            return ToolResult(output: "Error: path must start with / (e.g. /packs).")
        }
        var body = dict["body"] as? [String: Any]
        // Keys are the user's to type into Periscope; refused whether or not Periscope is running.
        if let why = PeriscopeEngine.handlesSecrets(method: method, path: path, body: body) {
            return ToolResult(output: "Error: refused: \(why). API keys, tokens and passwords never go through this tool. "
                              + "Ask the user to add the key in Periscope themselves (the Workshop: Private LoRA, Train in the cloud, "
                              + "Add key…; or in a terminal, from Periscope's engine folder: `python -m periscope.packs lora cloud login PROVIDER`), "
                              + "then carry on with POST /lora/cloud/plan.")
        }
        guard let engine = discover() else {
            return ToolResult(output: "Error: Periscope isn't running. Open the Periscope app (or run `python -m periscope` in its engine folder); it announces itself in ~/.periscope/engine.json.")
        }
        let route = PeriscopeEngine.routePath(path)
        if method == "POST", route == "/lora/cloud/submit", PeriscopeEngine.cloudProvider(body).isEmpty {
            return ToolResult(output: "Error: name the provider in the body (\"provider\": \"hf-jobs\", \"together\", \"fireworks\" or \"ssh\"), "
                              + "the same one you planned with; consent covers one provider only.")
        }
        if method == "POST", route == "/lora/cloud/submit" {
            // The user agrees to Periscope's plan, not to the model's account of it: plan the same upload here (it
            // uploads nothing), check the consent against that plan, quote that plan's sentence, and send it as the
            // consent's text, so what Periscope records as agreed to is what the user was shown.
            let plan: [String: Any]
            do {
                let answer = try await call(port: engine.port, method: "POST", path: "/lora/cloud/plan",
                                            body: PeriscopeEngine.cloudPlanBody(body))
                guard answer.status < 400, let json = answer.json as? [String: Any] else {
                    return ToolResult(output: "Error: nothing was sent. Periscope couldn't plan this upload (POST /lora/cloud/plan "
                                      + "with the same recipe, provider and options), so there is nothing to show the user. "
                                      + "Its answer: \(Self.render(answer, limit: 4_000))")
                }
                plan = json
            } catch {
                return ToolResult(output: "Error: nothing was sent. Periscope didn't answer the plan for this upload (\(error.localizedDescription)).")
            }
            if let problem = PeriscopeEngine.cloudConsentProblem(body ?? [:], plan: plan) { return ToolResult(output: problem) }
            let leaving = PeriscopeEngine.cloudSubmission(body, plan: plan)
            let ok = await context.requestPermission("periscope-\(UUID().uuidString)", Self.name, leaving.question)
            guard ok else { return ToolResult(output: leaving.declined) }
            var bookText = false
            if let second = leaving.bookTextQuestion {
                bookText = await context.requestPermission("periscope-\(UUID().uuidString)", Self.name, second)
                guard bookText else { return ToolResult(output: leaving.bookTextDeclined ?? leaving.declined) }
            }
            let agreed = PeriscopeEngine.agreedConsent(body ?? [:], plan: plan, bookText: bookText)
            body?["consent"] = agreed
        } else if let leaving = PeriscopeEngine.sendsDataOffMachine(method: method, path: path, body: body) {
            let ok = await context.requestPermission("periscope-\(UUID().uuidString)", Self.name, leaving.question)
            guard ok else { return ToolResult(output: leaving.declined) }
            if let second = leaving.bookTextQuestion {
                let books = await context.requestPermission("periscope-\(UUID().uuidString)", Self.name, second)
                guard books else { return ToolResult(output: leaving.bookTextDeclined ?? leaving.declined) }
            }
        }
        if let deleting = PeriscopeEngine.deletesCloudResults(method: method, path: path, body: body) {
            let ok = await context.requestPermission("periscope-\(UUID().uuidString)", Self.name, deleting.question)
            guard ok else { return ToolResult(output: deleting.declined) }
        }
        if PeriscopeEngine.changesWeights(method: method, path: route, body: body) {
            let ok = await context.requestPermission("periscope-\(UUID().uuidString)", Self.name,
                                                     "Periscope: \(method) \(path) — this changes a model's weights or writes a new model file.")
            guard ok else { return ToolResult(output: "Error: the user declined. Don't retry; ask what they'd like instead.") }
        }
        do {
            var result = try await call(port: engine.port, method: method, path: path, body: body)
            // A job: wait for it when asked.
            let wait = min(900, max(0, dict["wait"] as? Int ?? 0))
            if wait > 0, let job = result.json as? [String: Any], let id = job["id"] as? String, job["done"] as? Bool == false {
                let deadline = Date().addingTimeInterval(TimeInterval(wait))
                while Date() < deadline {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    result = try await call(port: engine.port, method: "GET", path: "/jobs/\(id)", body: nil)
                    if (result.json as? [String: Any])?["done"] as? Bool == true { break }
                }
            }
            return ToolResult(output: Self.render(result, limit: 12_000))
        } catch {
            return ToolResult(output: "Error: Periscope didn't answer (\(error.localizedDescription)).")
        }
    }

    struct Response { var status: Int; var json: Any?; var text: String }

    func call(port: Int, method: String, path: String, body: [String: Any]?) async throws -> Response {
        let json: Data? = try method == "POST" ? JSONSerialization.data(withJSONObject: body ?? [:]) : nil
        let (status, data) = try await transport(port, method, path, json)
        return Response(status: status, json: try? JSONSerialization.jsonObject(with: data), text: String(decoding: data, as: UTF8.self))
    }

    /// The engine over HTTP on this machine.
    static let http: Transport = { port, method, path, body in
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 600)
        request.httpMethod = method
        if method == "POST" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body ?? Data("{}".utf8)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    static func render(_ r: Response, limit: Int) -> String {
        var text = r.text
        if let json = r.json, let pretty = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
            text = String(decoding: pretty, as: UTF8.self)
        }
        if text.count > limit { text = String(text.prefix(limit)) + "\n… [\(text.count - limit) more characters]" }
        return r.status >= 400 ? "Error (HTTP \(r.status)): \(text)" : text
    }
}
