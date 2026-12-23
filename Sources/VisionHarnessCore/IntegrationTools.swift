import Foundation

// MARK: - The integration tools
//
// elevenlabs_speech and meshy_generate_3d: offered only while the user has saved the integration's key (see
// `ToolRegistry.integrationTools`). The key is read from the secret store when a call runs; it is never in a tool's
// description, arguments or output. Both write into the project, so both go through the same rule as write_file: a
// file inside the project is written without asking, one outside asks, and Plan mode asks. Meshy spends credits on
// every model, so outside Full access each new model asks first and the question says what it costs.

/// The Read Aloud choices the speech tool falls back on when a call names no voice or model.
public struct SpeechDefaults: Sendable, Equatable {
    public var voiceID: String?
    public var voiceName: String?
    public var model: String?

    public init(voiceID: String? = nil, voiceName: String? = nil, model: String? = nil) {
        self.voiceID = voiceID
        self.voiceName = voiceName
        self.model = model
    }
}

// MARK: elevenlabs_speech

public struct ElevenLabsSpeechTool: ToolExecutor {
    public static let name = "elevenlabs_speech"
    public static let spec = ToolSpec(
        name: name,
        description: "Turn text into spoken audio with the user's ElevenLabs account and save it as an .mp3 in the project. Uses the user's ElevenLabs characters (one per character of text). Returns the file's path. Leave voice out to use the user's chosen voice; pass a voice name or id to pick another (voices: true lists them, free). Models: eleven_flash_v2_5 (fast, cheapest), eleven_v4 (best quality), eleven_v4_turbo, eleven_multilingual_v2, eleven_v3.",
        parameters: #"{"type":"object","properties":{"text":{"type":"string","description":"What to say"},"voice":{"type":"string","description":"A voice name or voice id (default: the user's chosen voice)"},"model":{"type":"string","description":"ElevenLabs model id (default: the user's chosen model, else eleven_flash_v2_5)"},"path":{"type":"string","description":"Where to save the .mp3, relative to the project (default generated/audio/<words-of-the-text>.mp3). An existing file is never replaced."},"voices":{"type":"boolean","description":"List the account's voices instead of making speech"}},"required":[]}"#
    )

    let keys: IntegrationKeys
    let defaults: @Sendable () -> SpeechDefaults
    let protocolClasses: [AnyClass]?

    public init(keys: IntegrationKeys, defaults: @escaping @Sendable () -> SpeechDefaults = { SpeechDefaults() },
                protocolClasses: [AnyClass]? = nil) {
        self.keys = keys
        self.defaults = defaults
        self.protocolClasses = protocolClasses
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        guard let key = keys.key(for: .elevenLabs) else {
            return ToolResult(output: "Error: no ElevenLabs key is saved. Ask the user to add one in Settings ▸ Integrations.")
        }
        let client = ElevenLabsClient(key: key, protocolClasses: protocolClasses)
        if JSONArgs.bool(args, "voices", default: false) {
            do {
                let voices = try await client.voices()
                guard !voices.isEmpty else { return ToolResult(output: "The account has no voices it can use through the API.") }
                let lines = voices.prefix(100).map { "- \($0.name) (id \($0.id)\($0.category.map { ", \($0)" } ?? ""))" }
                return ToolResult(output: "\(voices.count) voice\(voices.count == 1 ? "" : "s"):\n" + lines.joined(separator: "\n"))
            } catch {
                return ToolResult(output: "Error: " + error.localizedDescription)
            }
        }
        let text = (JSONArgs.string(args, "text") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return ToolResult(output: "Error: text is required (or voices: true to list voices).") }
        let chosen = defaults()
        let model = nonEmpty(JSONArgs.string(args, "model")) ?? nonEmpty(chosen.model) ?? ElevenLabsClient.defaultModel
        let limit = ElevenLabsClient.characterLimit(model)
        if text.count > limit {
            return ToolResult(output: "Error: \(model) takes at most \(limit.formatted()) characters per request; this text has \(text.count.formatted()). Split it into parts and save each one.")
        }

        // The voice: an id as given, a name looked up in the account's voices, else the user's choice.
        var voice = ElevenLabsVoice(id: chosen.voiceID ?? ElevenLabsClient.fallbackVoice.id,
                                    name: chosen.voiceName ?? (chosen.voiceID == nil ? ElevenLabsClient.fallbackVoice.name : "your chosen voice"))
        if let asked = nonEmpty(JSONArgs.string(args, "voice")) {
            if Self.looksLikeVoiceID(asked) {
                voice = ElevenLabsVoice(id: asked, name: asked)
            } else {
                do {
                    let voices = try await client.voices()
                    guard let match = voices.first(where: { $0.name.caseInsensitiveCompare(asked) == .orderedSame })
                            ?? voices.first(where: { $0.name.localizedCaseInsensitiveContains(asked) }) else {
                        let names = voices.prefix(20).map(\.name).joined(separator: ", ")
                        return ToolResult(output: "Error: no voice called “\(asked)”. Some of the account's voices: \(names.isEmpty ? "none" : names).")
                    }
                    voice = match
                } catch {
                    return ToolResult(output: "Error: " + error.localizedDescription)
                }
            }
        }

        let url = IntegrationFiles.destination(JSONArgs.string(args, "path"), folder: "generated/audio",
                                               name: IntegrationFiles.slug(text), ext: "mp3", policy: context.policy)
        let shown = IntegrationFiles.shown(url, policy: context.policy)
        switch context.policy.checkWrite(path: url.path) {
        case .proceed: break
        case .deny(let reason): return ToolResult(output: "Error: \(reason)")
        case .ask:
            let detail = "Make speech with ElevenLabs (\(text.count.formatted()) characters of your ElevenLabs quota, voice \(voice.name)) and save it to \(url.path)"
            guard await context.requestPermission("elevenlabs-\(UUID().uuidString)", Self.name, detail) else {
                return ToolResult(output: "Error: the user declined. Don't try again — ask what they would like instead.")
            }
        }
        // Asked before anything is spent: another agent may be changing this file right now.
        if let refusal = await context.refusal(changing: [url], undone: "Nothing was made.") { return refusal }
        do {
            let audio = try await client.speech(text: text, voiceID: voice.id, model: model)
            try Task.checkCancellation()
            try IntegrationFiles.write(audio, to: url)
            context.fileLedger?.note(url)
            let size = ByteCountFormatter.string(fromByteCount: Int64(audio.count), countStyle: .file)
            return ToolResult(output: "Saved speech to \(shown) (\(size); \(text.count.formatted()) characters, voice \(voice.name), model \(model)).",
                              files: [FileChange(url, .created)])
        } catch is CancellationError {
            return ToolResult(output: "Error: cancelled by user.")
        } catch {
            return ToolResult(output: "Error: " + error.localizedDescription)
        }
    }

    /// ElevenLabs voice ids are 20 letters and digits ("6WwXjDDEMyNmFG95zycZ"); a name has spaces or is shorter.
    static func looksLikeVoiceID(_ text: String) -> Bool {
        text.count == 20 && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
            && text.contains(where: \.isNumber) && text.contains(where: \.isUppercase)
    }
}

// MARK: meshy_generate_3d

public struct MeshyGenerate3DTool: ToolExecutor {
    public static let name = "meshy_generate_3d"
    /// How long a call waits for Meshy by default, and at most (seconds). The engine's watchdog follows the call's own.
    public static let defaultTimeout = 600
    public static let maxTimeout = 1_500

    public static let spec = ToolSpec(
        name: name,
        description: "Make a 3D model with the user's Meshy account and save it in the project. COSTS MESHY CREDITS: about 30 for a textured model, 20 without texture (meshy-6-lite: 15 / 5). The user is asked first unless the chat has full access. mode text-to-3d takes a prompt (an object, at most 800 characters); image-to-3d takes image (a project file path — jpg, png or webp, up to 20 MB — or a public https URL). Waits for Meshy (usually about 2 minutes), then downloads the model (glb by default; fbx, obj, usdz, stl, 3mf) and returns its path. If the wait runs out, call again with task_id to pick the same task up without paying again.",
        parameters: #"{"type":"object","properties":{"mode":{"type":"string","enum":["text-to-3d","image-to-3d"],"description":"Default: image-to-3d when image is given, else text-to-3d"},"prompt":{"type":"string","description":"What to make (text-to-3d)"},"image":{"type":"string","description":"Picture to model (image-to-3d): a file path or a public https URL"},"texture":{"type":"boolean","description":"Paint the model (default true; false makes the bare mesh, which costs less)"},"texture_prompt":{"type":"string","description":"How to paint it, if different from the prompt"},"pbr":{"type":"boolean","description":"Also make metallic, roughness and normal maps (default false)"},"ai_model":{"type":"string","enum":["latest","meshy-7.1","meshy-6","meshy-6-lite"],"description":"Default latest"},"format":{"type":"string","enum":["glb","fbx","obj","usdz","stl","3mf"],"description":"File format to save (default glb, which carries its textures inside)"},"path":{"type":"string","description":"Where to save it, relative to the project (default generated/3d/<words-of-the-prompt>.<format>). An existing file is never replaced."},"timeout_seconds":{"type":"integer","description":"How long to wait for Meshy (default 600, at most 1500)"},"task_id":{"type":"string","description":"Pick up a task started earlier instead of starting (and paying for) a new one"}},"required":[]}"#
    )

    let keys: IntegrationKeys
    let protocolClasses: [AnyClass]?
    let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(keys: IntegrationKeys, protocolClasses: [AnyClass]? = nil,
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
                    try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                }) {
        self.keys = keys
        self.protocolClasses = protocolClasses
        self.sleep = sleep
    }

    /// The wait a call asked for, within bounds.
    public static func timeout(_ args: JSONString) -> Int {
        min(maxTimeout, max(60, JSONArgs.int(args, "timeout_seconds", default: defaultTimeout)))
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        // The engine's watchdog starts with the call, before the permission question: time the user spends answering
        // comes out of the wait, so the wait (not the watchdog) runs out first and the answer still names the task id.
        let began = Date()
        guard let key = keys.key(for: .meshy) else {
            return ToolResult(output: "Error: no Meshy key is saved. Ask the user to add one in Settings ▸ Integrations.")
        }
        let client = MeshyClient(key: key, protocolClasses: protocolClasses, sleep: sleep)
        let format = MeshyFormat(rawValue: (JSONArgs.string(args, "format") ?? "glb").lowercased()) ?? .glb
        let resumeID = nonEmpty(JSONArgs.string(args, "task_id"))
        let prompt = nonEmpty(JSONArgs.string(args, "prompt"))
        let image = nonEmpty(JSONArgs.string(args, "image"))
        let timeout = TimeInterval(Self.timeout(args))

        // What to make, unless an earlier task is being picked up.
        var job: MeshyJob?
        var imageNote = ""
        if resumeID == nil {
            let mode = JSONArgs.string(args, "mode")?.lowercased() ?? (image != nil ? "image-to-3d" : "text-to-3d")
            let source: MeshyJob.Source
            switch mode {
            case "image-to-3d", "image":
                guard let image else { return ToolResult(output: "Error: image-to-3d needs image (a file path or an https URL).") }
                switch Self.imageSource(image, policy: context.policy) {
                case .success(let (value, note)):
                    source = .image(value)
                    imageNote = note
                case .failure(let error):
                    return ToolResult(output: "Error: " + error.message)
                }
            case "text-to-3d", "text":
                guard let prompt else { return ToolResult(output: "Error: text-to-3d needs a prompt describing the object.") }
                source = .text(prompt)
            default:
                return ToolResult(output: "Error: mode is text-to-3d or image-to-3d.")
            }
            var aiModel = (JSONArgs.string(args, "ai_model") ?? "latest").lowercased()
            if !MeshyJob.aiModels.contains(aiModel) { aiModel = "latest" }
            job = MeshyJob(source: source, aiModel: aiModel, texture: JSONArgs.bool(args, "texture", default: true),
                           texturePrompt: nonEmpty(JSONArgs.string(args, "texture_prompt")),
                           pbr: JSONArgs.bool(args, "pbr", default: false), format: format)
        }

        let nameSource = prompt ?? image.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? resumeID ?? "model"
        let url = IntegrationFiles.destination(JSONArgs.string(args, "path"), folder: "generated/3d",
                                               name: IntegrationFiles.slug(nameSource), ext: format.rawValue,
                                               policy: context.policy)
        if let denied = await gate(job: job, imageNote: imageNote, destination: url, context: context) {
            return ToolResult(output: denied)
        }
        // Asked before anything is spent: another agent may be changing this file right now.
        if let refusal = await context.refusal(changing: [url], undone: "Nothing was made.") { return refusal }

        var lines: [String] = []
        let taskID: String
        var firstWait: TimeInterval?
        do {
            if let job {
                let started = try await client.create(job)
                taskID = started.id
                firstWait = started.retryAfter
                lines.append("Started Meshy task \(taskID) (\(Self.describe(job))).")
            } else {
                taskID = resumeID!
                lines.append("Picking up Meshy task \(taskID).")
            }
        } catch {
            return ToolResult(output: "Error: " + error.localizedDescription)
        }

        let progress = ProgressLog()
        let finished: MeshyTask
        do {
            let remaining = max(30, timeout - Date().timeIntervalSince(began))
            finished = try await client.wait(for: taskID, firstWait: firstWait, timeout: remaining,
                                             onProgress: { progress.add($0) })
        } catch is CancellationError {
            return ToolResult(output: (lines + ["Stopped waiting (cancelled). The task may still finish on Meshy's side: task_id \(taskID)."]).joined(separator: "\n"))
        } catch {
            return ToolResult(output: (lines + [progress.line, "Error: " + error.localizedDescription].compactMap { $0 }).joined(separator: "\n"))
        }
        if let line = progress.line { lines.append(line) }

        guard finished.status == .succeeded else {
            let why = finished.error.map { ": \($0)" } ?? "."
            lines.append("Error: the Meshy task ended \(finished.status.rawValue.lowercased())\(why) Meshy refunds the credits of a failed task.")
            return ToolResult(output: lines.joined(separator: "\n"))
        }
        guard let modelURL = finished.modelURLs[format.rawValue] else {
            let have = finished.modelURLs.keys.filter { $0 != "mtl" && !$0.hasPrefix("pre_") }.sorted().joined(separator: ", ")
            lines.append("Error: the task made no .\(format.rawValue) file (it has: \(have.isEmpty ? "none" : have)). Call again with the same task_id and one of those formats.")
            return ToolResult(output: lines.joined(separator: "\n"))
        }
        do {
            var files: [FileChange] = []
            let data = try await client.download(modelURL)
            try IntegrationFiles.write(data, to: url)
            context.fileLedger?.note(url)
            files.append(FileChange(url, .created))
            let size = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
            var saved = "Saved the model to \(IntegrationFiles.shown(url, policy: context.policy)) (\(size))"
            // An .obj names its materials in an .mtl beside it.
            if format == .obj, let mtlURL = finished.modelURLs["mtl"], let mtl = try? await client.download(mtlURL) {
                let mtlFile = IntegrationFiles.unused(url.deletingPathExtension().appendingPathExtension("mtl"))
                if (try? IntegrationFiles.write(mtl, to: mtlFile)) != nil {
                    files.append(FileChange(mtlFile, .created))
                    saved += " and its materials to \(IntegrationFiles.shown(mtlFile, policy: context.policy))"
                }
            }
            lines.append(saved + ".")
            if let credits = finished.consumedCredits { lines.append("Meshy credits used: \(credits).") }
            return ToolResult(output: lines.joined(separator: "\n"), files: files)
        } catch {
            lines.append("Error: the model was made but couldn't be saved: \(error.localizedDescription) Call again with task_id \(taskID) to download it without paying again (Meshy keeps it for 3 days).")
            return ToolResult(output: lines.joined(separator: "\n"))
        }
    }

    /// Nil when the call may go ahead; otherwise what to answer.
    func gate(job: MeshyJob?, imageNote: String, destination url: URL, context: ToolContext) async -> String? {
        let preset = context.policy.preset
        if preset == .fullAccess { return nil }
        guard let job else {
            // Picking up a task costs nothing more: only the write is checked.
            switch context.policy.checkWrite(path: url.path) {
            case .proceed: return nil
            case .deny(let reason): return "Error: \(reason)"
            case .ask:
                let approved = await context.requestPermission("meshy-\(UUID().uuidString)", Self.name,
                                                               "Download a Meshy model and save it to \(url.path)")
                return approved ? nil : "Error: the user declined. Don't try again — ask what they would like instead."
            }
        }
        if preset == .plan {
            return "Error: plan mode makes nothing and spends nothing. Put the 3D model in the plan instead."
        }
        var detail = "Generate a 3D model with Meshy — this spends about \(job.estimatedCredits) Meshy credits — "
        switch job.source {
        case .text(let prompt): detail += "from “\(prompt.prefix(200))”"
        case .image: detail += "from \(imageNote.isEmpty ? "a picture" : imageNote) (sent to Meshy)"
        }
        detail += ", and save it to \(url.path)"
        let approved = await context.requestPermission("meshy-\(UUID().uuidString)", Self.name, detail)
        return approved ? nil : "Error: the user declined. Don't try again — ask what they would like instead."
    }

    static func describe(_ job: MeshyJob) -> String {
        var parts = [job.aiModel, job.texture ? "textured" : "no texture"]
        if job.pbr { parts.append("PBR maps") }
        parts.append(job.format.rawValue)
        return parts.joined(separator: ", ")
    }

    /// What to send Meshy for `raw`: an https URL as it is, or a file read into a data: URI. The second value names it
    /// for the permission question.
    static func imageSource(_ raw: String, policy: PermissionPolicy) -> Result<(String, String), IntegrationError> {
        if raw.lowercased().hasPrefix("https://") { return .success((raw, raw)) }
        if raw.lowercased().hasPrefix("http://") {
            return .failure(IntegrationError("Meshy needs an https URL for a picture; http isn't accepted."))
        }
        if raw.lowercased().hasPrefix("data:image/") { return .success((raw, "a picture")) }
        let url = policy.resolve(raw).url
        let types = ["jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png", "webp": "image/webp"]
        guard let type = types[url.pathExtension.lowercased()] else {
            return .failure(IntegrationError("Meshy takes jpg, png or webp pictures; \(url.lastPathComponent) is none of those."))
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return .failure(IntegrationError("There's no file at \(url.path)."))
        }
        let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard size <= 20 * 1_024 * 1_024 else {
            return .failure(IntegrationError("\(url.lastPathComponent) is over Meshy's 20 MB limit for a picture."))
        }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            return .failure(IntegrationError("\(url.lastPathComponent) couldn't be read."))
        }
        return .success(("data:\(type);base64," + data.base64EncodedString(), url.path))
    }

    /// The percentages a task went through, for the result ("Progress: 0% → 40% → 100%").
    final class ProgressLog: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [Int] = []

        func add(_ value: Int) { lock.withLock { seen.append(value) } }

        var line: String? {
            let values = lock.withLock { seen }
            guard !values.isEmpty else { return nil }
            // A long wait reports many steps: keep the first, the last, and a handful between.
            var shown = values
            if values.count > 8 {
                let stride = Double(values.count - 1) / 7
                shown = (0..<8).map { values[Int((Double($0) * stride).rounded())] }
            }
            return "Progress: " + shown.map { "\($0)%" }.joined(separator: " → ")
        }
    }
}

private func nonEmpty(_ text: String?) -> String? {
    guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
    return trimmed
}

// MARK: - Registering and describing them

extension ToolRegistry {
    /// The tools for the integrations whose key is saved (none without keys).
    public static func integrationTools(keys: IntegrationKeys, speechDefaults: @escaping @Sendable () -> SpeechDefaults = { SpeechDefaults() },
                                        only configured: Set<Integration>? = nil) -> [any ToolExecutor] {
        let have = configured ?? keys.configured
        var tools: [any ToolExecutor] = []
        if have.contains(.elevenLabs) { tools.append(ElevenLabsSpeechTool(keys: keys, defaults: speechDefaults)) }
        if have.contains(.meshy) { tools.append(MeshyGenerate3DTool(keys: keys)) }
        return tools
    }
}

/// The system prompt's lines about the integration tools a chat has.
public enum IntegrationRules {
    public static func block(for configured: Set<Integration>) -> String? {
        guard !configured.isEmpty else { return nil }
        var lines = ["--- Integrations ---",
                     "The user connected these services with their own accounts. Each call spends from that account, so use them when the user asks for audio or a 3D model, not on your own initiative, and say what you made and where it is."]
        if configured.contains(.elevenLabs) {
            lines.append("- elevenlabs_speech: text to an .mp3 in the project (ElevenLabs; one character of the user's quota per character). Leave voice out for the user's own choice; voices: true lists the voices.")
        }
        if configured.contains(.meshy) {
            lines.append("- meshy_generate_3d: a 3D model (.glb by default) from a prompt or a picture, saved in the project. Costs Meshy credits (about 30 textured, 20 without) and takes a couple of minutes; make one model per request unless asked for more. If the wait runs out, call again with task_id rather than starting over.")
        }
        return lines.joined(separator: "\n")
    }
}
