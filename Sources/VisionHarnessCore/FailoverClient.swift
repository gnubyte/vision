import Foundation

// MARK: - Backups for the primary
//
// The primary model is wrapped so that a request it fails *before any output arrived* — it couldn't be reached,
// timed out, refused the key (401/403), lost the model (404), was busy (408, 429) or broke (5xx) — is tried on each
// backup in turn. A turn that ran on a backup is reported, so the chat can say so. When every candidate fails, the
// primary's own error is what comes out, so the usual outage retry and back-off take over unchanged. Nothing ever
// fails over mid-stream: once the primary has started answering, its answer is the answer. (Subagents don't use
// backups — the fleet already moves their tasks between servers.)

/// A turn that ran on a backup.
public struct FailoverNotice: Sendable, Equatable {
    public var primary: String
    public var backup: String
    /// Why the primary didn't answer ("the server refused the connection", "HTTP 503: overloaded").
    public var reason: String

    public init(primary: String, backup: String, reason: String) {
        self.primary = primary
        self.backup = backup
        self.reason = reason
    }

    /// "Spark didn't answer (the server refused the connection), so this turn ran on Kimi Code."
    public var text: String { "\(primary) didn't answer (\(reason)), so this turn ran on \(backup)." }
}

public struct FailoverClient: ProviderClient {
    public let primary: any ProviderClient
    public let backups: [any ProviderClient]
    /// Called (on any thread) when a request ran on a backup.
    public let onFailover: @Sendable (FailoverNotice) -> Void
    private let state: FailoverState

    /// How long the primary is passed over (tried last instead of first) after it failed — so a multi-step turn
    /// doesn't wait for a dead server on every step.
    public static let coolDown: TimeInterval = 60

    /// How long a primary that timed out is passed over. A server that accepts the connection and then says
    /// nothing (a wedged GPU, a worker stuck in prefill) costs the full idle timeout every time it is tried, so it
    /// rests much longer than one that refuses at once and costs nothing to try again.
    public static let timeoutRest: TimeInterval = 10 * 60

    /// `shareKey` puts this client's memory of the primary's failures in a table every chat shares (the app passes
    /// the primary's route): what one chat learns about a dead primary, the others don't each pay for again. Nil
    /// keeps it to this client (tests, one-off clients).
    public init(primary: any ProviderClient, backups: [any ProviderClient],
                now: @escaping @Sendable () -> Date = { Date() },
                shareKey: String? = nil,
                onFailover: @escaping @Sendable (FailoverNotice) -> Void = { _ in }) {
        self.primary = primary
        self.backups = backups
        self.onFailover = onFailover
        self.state = shareKey.map { FailoverState.shared(for: $0, now: now) } ?? FailoverState(now: now)
    }

    /// The share key for a primary route: its identity and its server, so two routes that happen to share a name
    /// on different servers don't share a verdict.
    public static func shareKey(for primary: ProviderProfile) -> String {
        "\(primary.routeID)|\(primary.baseURL.lowercased())"
    }

    /// How long the primary rests after `error`: long after a timeout, as long as the server asked after a
    /// throttled reply, the usual minute otherwise.
    static func rest(after error: Error) -> TimeInterval {
        if isTimeout(error) { return timeoutRest }
        if let hint = RequestRetry.hint(for: error) { return max(coolDown, hint) }
        return coolDown
    }

    /// The server took the request and then said nothing for too long.
    static func isTimeout(_ error: Error) -> Bool {
        if let url = error as? URLError { return url.code == .timedOut }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return ns.code == NSURLErrorTimedOut }
        switch error as? LLMError {
        case .http(let status, _)?, .rejected(let status, _, _, _)?:
            return status == 408 || status == 504 || status == 524
        case .connection(let why)?:
            return why.contains("timed out")
        case .sse(let why)?:
            // The stream watchdogs' wording (OpenAI-compatible and Bedrock): the server went quiet.
            return why.hasPrefix("no data from")
        default:
            return false
        }
    }

    public var profile: ProviderProfile { primary.profile }

    public func listModels() async throws -> [String] { try await primary.listModels() }

    public func modelInfo(_ model: String?) async -> ModelInfo? { await primary.modelInfo(model) }

    /// Whether a failure that came before any output means "try a backup": the server couldn't be reached or
    /// timed out, refused the key, lost the model, was busy, or broke.
    public static func failsOver(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let llm = error as? LLMError {
            switch llm {
            case .connection, .sse:
                return true
            case .http(let status, _), .rejected(let status, _, _, _), .throttled(let status, _, _):
                return [401, 403, 404, 408, 429, OpenAIClient.untrustedCertificateStatus].contains(status) || (500...599).contains(status)
            case .noModel, .unsupported, .overflow:
                return false
            }
        }
        if let url = error as? URLError { return url.code != .cancelled }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain || ns.domain == NSPOSIXErrorDomain
    }

    public func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let primary = self.primary, backups = self.backups, state = self.state, report = self.onFailover
        return AsyncThrowingStream { continuation in
            let task = Task {
                // The primary first — unless it failed a moment ago, then it goes last.
                let passedOver = state.primaryResting
                var order: [(client: any ProviderClient, isPrimary: Bool)] = [(primary, true)] + backups.map { ($0, false) }
                if passedOver, !backups.isEmpty { order.append(order.removeFirst()) }
                var primaryError: Error?
                var firstFailure: Error?
                for candidate in order {
                    if Task.isCancelled { continuation.finish(throwing: CancellationError()); return }
                    var sent = request
                    if !candidate.isPrimary { sent = request.with(model: candidate.client.profile.model) }
                    var reprobed = false
                    while true {
                        var started = false
                        do {
                            for try await event in candidate.client.stream(sent) {
                                if !started {
                                    started = true
                                    if candidate.isPrimary {
                                        state.primaryAnswered()
                                    } else {
                                        let why = primaryError ?? state.lastPrimaryError
                                        report(FailoverNotice(primary: Self.label(primary.profile), backup: Self.label(candidate.client.profile),
                                                              reason: why.map(RequestRetry.reason(for:)) ?? "it failed a moment ago"))
                                    }
                                }
                                continuation.yield(event)
                            }
                            continuation.finish()
                            return
                        } catch {
                            // Mid-stream, or stopped: that's the answer.
                            if started || error is CancellationError || Task.isCancelled {
                                continuation.finish(throwing: error)
                                return
                            }
                            // A backup that no longer serves the model it was set up with (a Spark Swapper box switched
                            // models since): ask it what it serves now, once, and send that.
                            if !candidate.isPrimary, !reprobed, Self.modelGone(error),
                               let served = await candidate.client.modelInfo(nil)?.id, !served.isEmpty, served != sent.model {
                                reprobed = true
                                sent = request.with(model: served)
                                continue
                            }
                            if firstFailure == nil { firstFailure = error }
                            if candidate.isPrimary {
                                primaryError = error
                                // A failure that isn't the server's (a malformed request, an overflow): no backup helps.
                                guard Self.failsOver(error), !backups.isEmpty else {
                                    continuation.finish(throwing: error)
                                    return
                                }
                                state.primaryFailed(error)
                            }
                            break
                        }
                    }
                }
                // Everyone failed: the primary's error, so the usual outage handling takes over.
                continuation.finish(throwing: primaryError ?? state.lastPrimaryError ?? firstFailure ?? LLMError.connection("no model answered"))
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The server doesn't know the model asked for (404).
    static func modelGone(_ error: Error) -> Bool {
        switch error as? LLMError {
        case .http(404, _)?, .rejected(404, _, _, _)?: return true
        default: return false
        }
    }

    /// How a route is named in the notice: its own name, else its model.
    static func label(_ profile: ProviderProfile) -> String {
        profile.name.isEmpty ? profile.model : profile.name
    }
}

/// When the primary last failed, shared by every request through one `FailoverClient` — or, with a share key, by
/// every chat whose main model is that primary.
final class FailoverState: @unchecked Sendable {
    private let lock = NSLock()
    private let now: @Sendable () -> Date
    private var failedAt: Date?
    private var restFor: TimeInterval = FailoverClient.coolDown
    private var error: Error?

    init(now: @escaping @Sendable () -> Date) { self.now = now }

    private static let tableLock = NSLock()
    nonisolated(unsafe) private static var table: [String: FailoverState] = [:]

    /// Forget what every shared state learned (tests: a primary one test made fail must not rest in the next).
    static func forgetShared() { tableLock.withLock { table.removeAll() } }

    /// The state every client with this share key uses. Few keys exist (one per primary route ever used), so the
    /// table is never pruned.
    static func shared(for key: String, now: @escaping @Sendable () -> Date) -> FailoverState {
        tableLock.withLock {
            if let state = table[key] { return state }
            let state = FailoverState(now: now)
            table[key] = state
            return state
        }
    }

    /// The primary failed recently enough that it should be tried last (see `FailoverClient.rest(after:)`).
    var primaryResting: Bool {
        lock.withLock { failedAt.map { now().timeIntervalSince($0) < restFor } ?? false }
    }

    var lastPrimaryError: Error? { lock.withLock { error } }

    func primaryFailed(_ error: Error) {
        let rest = FailoverClient.rest(after: error)
        lock.withLock {
            failedAt = now()
            restFor = rest
            self.error = error
        }
    }

    func primaryAnswered() {
        lock.withLock {
            failedAt = nil
            restFor = FailoverClient.coolDown
            error = nil
        }
    }
}

extension LLMRequest {
    /// The same request for another model (a backup serves its own).
    func with(model: String) -> LLMRequest {
        LLMRequest(systemPrompt: systemPrompt, messages: messages, tools: tools, model: model,
                   temperature: temperature, maxTokens: maxTokens, thinking: thinking)
    }
}
