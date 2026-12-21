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

    /// Book pages leaving this machine: an import that lets a hosted (non-local) reader see them.
    static func sendsBookPagesOut(method: String, path: String, body: [String: Any]?) -> Bool {
        guard method == "POST", path.hasPrefix("/packs/"), path.hasSuffix("/import/book") else { return false }
        return (body?["allow_hosted"] as? Bool) == true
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

    /// Calls that send the user's data to someone else: book pages read by a hosted (non-local) reader, text from
    /// books the user owns going to a hosted model through any other call (`allow_hosted: true` on a score, a
    /// benchmark, a LoRA eval: Periscope refuses those without it), and a LoRA recipe's training data uploaded to a
    /// cloud training provider (POST /lora/cloud/submit). Nil when nothing leaves. Periscope enforces its own consent
    /// too; this is the user's yes, so the model can't give it for them.
    static func sendsDataOffMachine(method: String, path: String, body: [String: Any]?) -> DataLeaving? {
        let route = routePath(path)
        if sendsBookPagesOut(method: method, path: route, body: body) {
            return DataLeaving(destination: "a hosted reader model",
                               question: "Periscope: \(route) — pages of your book will be sent to a hosted (non-local) reader model.",
                               declined: "Error: the user declined sending book pages to a hosted reader. Import with the local reader (leave allow_hosted out) instead.")
        }
        if method == "POST", route == "/lora/cloud/submit" { return cloudSubmission(body) }
        if method == "POST", (body?["allow_hosted"] as? Bool) == true {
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

    /// What a cloud submission (POST /lora/cloud/submit) sends, to whom, and the questions to ask.
    static func cloudSubmission(_ body: [String: Any]?) -> DataLeaving {
        let provider = cloudProvider(body)
        let destination = cloudDestination(provider, body: body)
        let consent = body?["consent"] as? [String: Any] ?? [:]
        var question = "Periscope: POST /lora/cloud/submit — uploads your training data"
        if let recipe = body?["recipe"] as? String, !recipe.isEmpty { question += " (recipe \(recipe))" }
        question += " to \(destination), a third party, to train a LoRA there. It stays there until you run forget."
        if let said = consent["text"] as? String, !said.isEmpty {
            let limit = 600
            let shown: String = said.count > limit ? String(said.prefix(limit)) + " … (the rest is in the plan)" : said
            question += " The plan says: “\(shown)”"
        }
        var leaving = DataLeaving(
            destination: destination, question: question,
            declined: "Error: the user declined uploading their training data to \(destination). Don't retry and "
                + "don't send it another way; ask what they'd like instead (training on their own machines uploads nothing).")
        if (consent["private_data_ok"] as? Bool) == true {
            leaving.bookTextQuestion = "Periscope: POST /lora/cloud/submit — the training data includes text from books "
                + "you own (personal copies, for your private use). Send that text to \(destination) too? This is a "
                + "second, separate yes."
            leaving.bookTextDeclined = "Error: the user agreed to the upload but not to sending text from books they own "
                + "to \(destination). Don't set consent.private_data_ok; offer a recipe made without the book packs, "
                + "or training on their own machines."
        }
        return leaving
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

    /// The first dictionary key, at any depth, named like a credential (HF_TOKEN, api_key, password, …).
    static func secretKey(in value: Any) -> String? {
        if let dict = value as? [String: Any] {
            for (key, inner) in dict {
                let name = key.uppercased().replacingOccurrences(of: "-", with: "_")
                if ["TOKEN", "SECRET", "PASSWORD", "PASSWD", "API_KEY", "APIKEY", "ACCESS_KEY", "PRIVATE_KEY",
                    "CREDENTIAL", "CREDS"].contains(where: { name.contains($0) }) { return key }
                if let found = secretKey(in: inner) { return found }
            }
        } else if let list = value as? [Any] {
            for inner in list { if let found = secretKey(in: inner) { return found } }
        }
        return nil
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
        Variants (the user's own version of a model file, rebuilt from packs): POST /variants/inspect {model_path} (can it be trained here, or retrieval only, and why) · POST /variants/plan {model_path, packs:[…]} · POST /variants/explain {plan} · POST /variants/build {name, model_path, packs, register} (job) · GET /variants · GET /variants/{slug} · POST /variants/{slug}/rebuild {model_path} (job: a newer base model)
        Godot as the judge: GET /godot · POST /godot/install (job) · GET /godot/tasks · POST /godot/check {code} · POST /packs/{pack}/godot/verify (job) · POST /packs/{pack}/godot/loop {task, n, generator:{base_url, model}} (job) · POST /packs/seed/godot-docs {version:"4.8-stable"} (job)
        More Godot knowledge (all jobs): POST /packs/seed/godot-manual {version, pages} (the manual's best practices) · POST /packs/seed/godot-demos {version, demos:"curated"|"all"|[names], pack} (the official demo projects) · POST /packs/seed/game-feel {confirm, with_references} ("Game feel & 3Cs") · POST /packs/{pack}/godot/references {tasks} (the suite's reference answers as confirmed behaviours) · POST /packs/{pack}/lint (lints every script in a pack) · GET /packs/game-feel/checklist?topic=camera&format=text (a game-feel review checklist). Code checks: POST /godot/check {code, strict:"typed"|"all"} (adds Godot's warnings) · POST /godot/lint {code} (findings: line, rule, severity, message, hint)
        Godot benchmark (how good is a model at Godot, and does context fix it?): POST /godot/bench {target_url, model, tasks, n, conditions:["closed","rules","retrieval","rules+retrieval"], packs, thinking} (job: a godot-bench/1 report) · GET /godot/bench (past reports) · GET /godot/bench/{id} · GET /godot/bench/compare?a=ID&b=ID · POST /godot/run {task, code} (one task's checks on a script)
        Books the user owns: POST /packs/{pack}/import/book {paths:[…]} (job; EPUB, PDF or page photos; DRM-protected books are refused; read by a local model unless allow_hosted:true, which only the user can agree to)
        Private LoRA (Qwen4 trained on the user's Spark, GLM-5.3-Flash on rented GPUs; benchmark first): POST /packs/training-export {packs, out, prefs} (job) · POST /lora/recipe {model:"qwen4"|"glm"|"auto", packs, out, base_gguf, base_hf, route} (job: a recipe folder to copy to the trainer) · GET /lora/recipes · GET /lora/recipes/{slug} · POST /lora/eval {url, model, adapter_url, adapter_model | toggle_lora:true, packs, recipe, godot, n} (job: base vs adapter, keep or not; one model at a time: save_base_report:true, then against_report:"latest"). Converting, fusing, merging and EXL3 run on the Spark (CLI only). allow_hosted:true in any call sends text from the user's books to a model outside their machines: only they can agree (you'll be asked)
        Cloud training (uploads the recipe's data to a provider): GET /lora/cloud/providers · GET /lora/cloud/providers/{name}?check=true (does the key work) · POST /lora/cloud/plan {recipe, provider, options} (uploads nothing; show its consent.text word for word) · POST /lora/cloud/submit {recipe, provider, options, consent} (the plan's consent block, same options; the user is asked here, and again for book text) · GET /lora/cloud/jobs · GET /lora/cloud/jobs/{id}?logs=200 · POST /lora/cloud/jobs/{id}/fetch (job; next_steps) · POST /lora/cloud/jobs/{id}/cancel · POST /lora/cloud/jobs/{id}/forget (deletes the uploads). Keys never go through this tool: /lora/cloud/login is refused; the user saves them in Periscope
        Jobs return {id, done:false}: pass wait (seconds) to wait for them here, or poll GET /jobs/{id}. The model-workshop skill walks through all of this.
        """,
        parameters: #"{"type":"object","properties":{"method":{"type":"string","enum":["GET","POST"]},"path":{"type":"string","description":"e.g. /packs or /packs/godot-4/score"},"body":{"type":"object","description":"JSON body for POST."},"wait":{"type":"integer","description":"Seconds to wait for a job to finish (max 900)."}},"required":["method","path"]}"#
    )

    public let discover: @Sendable () -> PeriscopeEngine.Info?
    public init(discover: @escaping @Sendable () -> PeriscopeEngine.Info? = { PeriscopeEngine.discover() }) {
        self.discover = discover
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let dict = JSONArgs.dictionary(args)
        let method = (dict["method"] as? String ?? "GET").uppercased()
        let path = dict["path"] as? String ?? ""
        guard method == "GET" || method == "POST" else { return ToolResult(output: "Error: method is GET or POST.") }
        guard path.hasPrefix("/"), !path.contains("://"), !path.contains("..") else {
            return ToolResult(output: "Error: path must start with / (e.g. /packs).")
        }
        let body = dict["body"] as? [String: Any]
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
        if let leaving = PeriscopeEngine.sendsDataOffMachine(method: method, path: path, body: body) {
            let ok = await context.requestPermission("periscope-\(UUID().uuidString)", Self.name, leaving.question)
            guard ok else { return ToolResult(output: leaving.declined) }
            if let second = leaving.bookTextQuestion {
                let books = await context.requestPermission("periscope-\(UUID().uuidString)", Self.name, second)
                guard books else { return ToolResult(output: leaving.bookTextDeclined ?? leaving.declined) }
            }
        }
        if PeriscopeEngine.changesWeights(method: method, path: route, body: body) {
            let ok = await context.requestPermission("periscope-\(UUID().uuidString)", Self.name,
                                                     "Periscope: \(method) \(path) — this changes a model's weights or writes a new model file.")
            guard ok else { return ToolResult(output: "Error: the user declined. Don't retry; ask what they'd like instead.") }
        }
        do {
            var result = try await Self.call(port: engine.port, method: method, path: path, body: body)
            // A job: wait for it when asked.
            let wait = min(900, max(0, dict["wait"] as? Int ?? 0))
            if wait > 0, let job = result.json as? [String: Any], let id = job["id"] as? String, job["done"] as? Bool == false {
                let deadline = Date().addingTimeInterval(TimeInterval(wait))
                while Date() < deadline {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    result = try await Self.call(port: engine.port, method: "GET", path: "/jobs/\(id)", body: nil)
                    if (result.json as? [String: Any])?["done"] as? Bool == true { break }
                }
            }
            return ToolResult(output: Self.render(result, limit: 12_000))
        } catch {
            return ToolResult(output: "Error: Periscope didn't answer (\(error.localizedDescription)).")
        }
    }

    struct Response { var status: Int; var json: Any?; var text: String }

    static func call(port: Int, method: String, path: String, body: [String: Any]?) async throws -> Response {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 600)
        request.httpMethod = method
        if method == "POST" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body ?? [:])
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return Response(status: status, json: try? JSONSerialization.jsonObject(with: data), text: String(decoding: data, as: UTF8.self))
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
