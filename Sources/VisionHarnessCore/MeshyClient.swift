import Foundation

// MARK: - Meshy
//
// 3D models with the user's Meshy key, through API v2 (https://api.meshy.ai/openapi/v2): the free balance check
// Settings runs, a one-call text-to-3D or image-to-3D task, polling the task until it is done, and downloading the
// model it made. v1 and the text-to-3D preview/refine steps stop working in March 2027, so neither is used. The key
// travels as `Authorization: Bearer` to Meshy's API only: the finished model comes from a signed URL on another host,
// which is fetched without it.

/// The file formats a model can be saved in.
public enum MeshyFormat: String, CaseIterable, Sendable {
    case glb, fbx, obj, usdz, stl
    case threeMF = "3mf"
}

/// What to make.
public struct MeshyJob: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        /// Text to 3D: a description of the object (at most 800 characters).
        case text(String)
        /// Image to 3D: a public https URL or a data: URI (jpg, png or webp).
        case image(String)
    }

    public var source: Source
    /// latest (Meshy 7.5), meshy-7.1, meshy-6, meshy-6-lite. meshy-7 is no longer a geometry model.
    public var aiModel: String
    /// Paint the model (base colour, and PBR maps when `pbr`); off makes the bare mesh, which costs less.
    public var texture: Bool
    public var texturePrompt: String?
    public var pbr: Bool
    public var format: MeshyFormat

    public init(source: Source, aiModel: String = "latest", texture: Bool = true, texturePrompt: String? = nil,
                pbr: Bool = false, format: MeshyFormat = .glb) {
        self.source = source
        self.aiModel = aiModel
        self.texture = texture
        self.texturePrompt = texturePrompt
        self.pbr = pbr
        self.format = format
    }

    /// The geometry models a call may name.
    public static let aiModels = ["latest", "meshy-7.1", "meshy-6", "meshy-6-lite"]
    /// The texture model sent with a textured task.
    public static let textureModel = "meshy-7"

    /// Roughly what the task costs, in Meshy credits (Meshy's price list, December 2026).
    public var estimatedCredits: Int {
        let lite = aiModel == "meshy-6-lite"
        return texture ? (lite ? 15 : 30) : (lite ? 5 : 20)
    }

    /// The request body.
    var body: [String: Any] {
        var body: [String: Any] = ["ai_model": aiModel, "should_texture": texture, "target_formats": [format.rawValue]]
        switch source {
        case .text(let prompt): body["prompt"] = String(prompt.prefix(800))
        case .image(let url): body["image_url"] = url
        }
        if texture {
            body["texture_model"] = Self.textureModel
            if let texturePrompt, !texturePrompt.isEmpty { body["texture_prompt"] = String(texturePrompt.prefix(600)) }
            if pbr { body["enable_pbr"] = true }
        }
        return body
    }
}

/// The account's credits.
public struct MeshyBalance: Equatable, Sendable {
    public var balance: Int
    public var monthly: Int?
    public var permanent: Int?
    public var resetsAt: Date?

    public init(balance: Int, monthly: Int? = nil, permanent: Int? = nil, resetsAt: Date? = nil) {
        self.balance = balance
        self.monthly = monthly
        self.permanent = permanent
        self.resetsAt = resetsAt
    }

    /// "1,200 credits (1,000 monthly, 200 kept) · monthly credits reset 3 Jan 2027".
    public var summary: String {
        var text = "\(balance.formatted()) credits"
        if let monthly, let permanent { text += " (\(monthly.formatted()) monthly, \(permanent.formatted()) kept)" }
        if let resetsAt { text += " · monthly credits reset \(resetsAt.formatted(date: .abbreviated, time: .omitted))" }
        return text
    }
}

/// A task as Meshy reports it.
public struct MeshyTask: Equatable, Sendable {
    public enum Status: String, Sendable {
        case pending = "PENDING", inProgress = "IN_PROGRESS", succeeded = "SUCCEEDED", failed = "FAILED"
        case canceled = "CANCELED", expired = "EXPIRED"

        public var isFinal: Bool { self == .succeeded || self == .failed || self == .canceled || self == .expired }
    }

    public var id: String
    public var status: Status
    public var progress: Int
    /// The model's files by format (glb, fbx, obj, usdz, stl, 3mf, mtl).
    public var modelURLs: [String: URL]
    public var thumbnailURL: URL?
    public var error: String?
    public var consumedCredits: Int?
    /// How long Meshy asked to wait before looking again.
    public var retryAfter: TimeInterval?

    public init(id: String, status: Status, progress: Int = 0, modelURLs: [String: URL] = [:], thumbnailURL: URL? = nil,
                error: String? = nil, consumedCredits: Int? = nil, retryAfter: TimeInterval? = nil) {
        self.id = id
        self.status = status
        self.progress = progress
        self.modelURLs = modelURLs
        self.thumbnailURL = thumbnailURL
        self.error = error
        self.consumedCredits = consumedCredits
        self.retryAfter = retryAfter
    }
}

public struct MeshyClient: Sendable {
    public static let service = "Meshy"
    public static let defaultBaseURL = URL(string: "https://api.meshy.ai/openapi/v2")!
    /// The shared test-mode key Meshy retired on 16 September 2026 (it answers 401 now).
    public static let retiredTestKey = "msy_dummy_api_key_for_test_mode_12345678"
    /// How often to look at a task when Meshy doesn't say.
    public static let defaultPollInterval: TimeInterval = 5

    public let key: String
    public let baseURL: URL
    let session: URLSession
    /// Waits between polls (tests make it instant).
    let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(key: String, baseURL: URL = MeshyClient.defaultBaseURL, protocolClasses: [AnyClass]? = nil,
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
                    try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                }) {
        self.key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        self.baseURL = baseURL
        self.session = IntegrationHTTP.session(protocolClasses: protocolClasses)
        self.sleep = sleep
    }

    // MARK: Requests

    private func request(_ path: String, method: String = "GET") -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    public func balanceRequest() -> URLRequest { request("balance") }

    public func createRequest(_ job: MeshyJob) -> URLRequest {
        let path: String
        switch job.source {
        case .text: path = "text-to-3d"
        case .image: path = "image-to-3d"
        }
        var request = request(path, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: job.body, options: [.sortedKeys])
        return request
    }

    public func taskRequest(_ id: String) -> URLRequest {
        request("tasks/\(id.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_"))) ?? id)")
    }

    /// A finished model's file. Signed URLs carry their own permission, so the key is not sent with it.
    public func downloadRequest(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        return request
    }

    // MARK: Calls

    /// The account's credits (free to ask).
    public func balance() async throws -> MeshyBalance {
        guard !key.isEmpty else { throw IntegrationError("No Meshy key is saved.") }
        let (data, _) = try await IntegrationHTTP.send(balanceRequest(), session: session, service: Self.service)
        let object = IntegrationHTTP.json(data) ?? [:]
        guard let balance = (object["balance"] as? NSNumber)?.intValue else {
            throw IntegrationError("Meshy's balance answer had no balance in it.")
        }
        let reset = (object["monthly_resets_at"] as? NSNumber)?.doubleValue
        return MeshyBalance(balance: balance, monthly: (object["monthly_credits"] as? NSNumber)?.intValue,
                            permanent: (object["permanent_credits"] as? NSNumber)?.intValue,
                            resetsAt: reset.map { Date(timeIntervalSince1970: $0 / 1000) })
    }

    /// Start a task; its id and how long to wait before the first look.
    public func create(_ job: MeshyJob) async throws -> (id: String, retryAfter: TimeInterval?) {
        guard !key.isEmpty else { throw IntegrationError("No Meshy key is saved.") }
        let (data, response) = try await IntegrationHTTP.send(createRequest(job), session: session, service: Self.service)
        let object = IntegrationHTTP.json(data) ?? [:]
        // v2 answers with the task object; older answers were {"result": "<id>"}.
        guard let id = (object["id"] as? String) ?? (object["result"] as? String), !id.isEmpty else {
            throw IntegrationError("Meshy started nothing: its answer had no task id.")
        }
        return (id, Self.retryAfter(response))
    }

    /// The task as it stands.
    public func task(_ id: String) async throws -> MeshyTask {
        let (data, response) = try await IntegrationHTTP.send(taskRequest(id), session: session, service: Self.service)
        guard var task = Self.task(data) else { throw IntegrationError("Meshy's answer about task \(id) couldn't be read.") }
        task.retryAfter = Self.retryAfter(response)
        return task
    }

    static func task(_ data: Data) -> MeshyTask? {
        guard let object = IntegrationHTTP.json(data), let id = object["id"] as? String else { return nil }
        let status = MeshyTask.Status(rawValue: (object["status"] as? String ?? "").uppercased()) ?? .pending
        // v2 keeps the results under "output"; the legacy routes had them at the top.
        let output = object["output"] as? [String: Any] ?? object
        var urls: [String: URL] = [:]
        for (format, value) in output["model_urls"] as? [String: Any] ?? [:] {
            if let text = value as? String, !text.isEmpty, let url = URL(string: text) { urls[format.lowercased()] = url }
        }
        let thumbnail = (output["thumbnail_url"] as? String).flatMap(URL.init(string:))
        var error: String?
        if let failure = object["task_error"] as? [String: Any], let message = failure["message"] as? String, !message.isEmpty {
            error = message
        } else if let message = object["task_error"] as? String, !message.isEmpty {
            error = message
        }
        return MeshyTask(id: id, status: status, progress: (object["progress"] as? NSNumber)?.intValue ?? 0,
                         modelURLs: urls, thumbnailURL: thumbnail, error: error,
                         consumedCredits: (object["consumed_credits"] as? NSNumber)?.intValue)
    }

    static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After"), let seconds = Double(value), seconds >= 0 else { return nil }
        return seconds
    }

    /// Look at the task until it finishes or `timeout` runs out, telling `onProgress` each new percentage. Meshy's
    /// Retry-After sets the pace (5 s when it doesn't say, never more than 30 s). Polls count against the rate limit, so
    /// a 429 waits and tries again rather than failing.
    public func wait(for id: String, firstWait: TimeInterval? = nil, timeout: TimeInterval,
                     onProgress: @Sendable (Int) -> Void = { _ in }) async throws -> MeshyTask {
        let started = Date()
        var pause = firstWait ?? Self.defaultPollInterval
        var lastProgress = -1
        while true {
            try await sleep(min(max(pause, 1), 30))
            try Task.checkCancellation()
            let current: MeshyTask
            do {
                current = try await task(id)
            } catch let error as IntegrationError where error.status == 429 {
                pause = Self.defaultPollInterval * 2
                if Date().timeIntervalSince(started) > timeout { throw Self.timedOut(id, progress: lastProgress, timeout: timeout) }
                continue
            }
            if current.progress != lastProgress {
                lastProgress = current.progress
                onProgress(current.progress)
            }
            if current.status.isFinal { return current }
            if Date().timeIntervalSince(started) > timeout { throw Self.timedOut(id, progress: lastProgress, timeout: timeout) }
            pause = current.retryAfter ?? Self.defaultPollInterval
        }
    }

    static func timedOut(_ id: String, progress: Int, timeout: TimeInterval) -> IntegrationError {
        IntegrationError("Meshy task \(id) wasn't finished after \(Int(timeout)) s (\(max(progress, 0))% done). It keeps running on Meshy's side: call again with task_id \"\(id)\" to pick it up without paying again.")
    }

    /// A finished model's file.
    public func download(_ url: URL) async throws -> Data {
        let (data, _) = try await IntegrationHTTP.send(downloadRequest(url), session: session, service: Self.service)
        guard !data.isEmpty else { throw IntegrationError("Meshy's model file came back empty.") }
        return data
    }
}
