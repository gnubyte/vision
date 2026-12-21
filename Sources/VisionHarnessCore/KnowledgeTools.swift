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
        More Godot knowledge (all jobs): POST /packs/seed/godot-manual {version, pages} (the manual's best practices) · POST /packs/seed/godot-demos {version, demos:"curated"|"all"|[names], pack} (the official demo projects) · POST /packs/seed/game-feel {confirm, with_references} ("Game feel & 3Cs") · POST /packs/{pack}/godot/references {tasks} (the suite's reference answers as confirmed behaviours). Code checks: POST /godot/check {code, strict:"typed"|"all"} (adds Godot's warnings) · POST /godot/lint {code} (findings: line, rule, severity, message, hint)
        Godot benchmark (how good is a model at Godot, and does context fix it?): POST /godot/bench {target_url, model, tasks, n, conditions:["closed","rules","retrieval","rules+retrieval"], packs, thinking} (job: a godot-bench/1 report) · GET /godot/bench (past reports) · GET /godot/bench/{id}
        Books the user owns: POST /packs/{pack}/import/book {paths:[…]} (job; EPUB, PDF or page photos; DRM-protected books are refused; read by a local model unless allow_hosted:true, which only the user can agree to)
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
        guard let engine = discover() else {
            return ToolResult(output: "Error: Periscope isn't running. Open the Periscope app (or run `python -m periscope` in its engine folder); it announces itself in ~/.periscope/engine.json.")
        }
        let body = dict["body"] as? [String: Any]
        if PeriscopeEngine.sendsBookPagesOut(method: method, path: path, body: body) {
            let ok = await context.requestPermission("periscope-\(UUID().uuidString)", Self.name,
                                                     "Periscope: \(path) — pages of your book will be sent to a hosted (non-local) reader model.")
            guard ok else { return ToolResult(output: "Error: the user declined sending book pages to a hosted reader. Import with the local reader (leave allow_hosted out) instead.") }
        }
        if PeriscopeEngine.changesWeights(method: method, path: path, body: body) {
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
